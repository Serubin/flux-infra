#!/usr/bin/env bash

# Installs main's kube-prometheus-stack in k3s, upgrades to the repo's version, rolls back as a Flux revert does, and checks the stack at each stage.
# usage: scripts/test-monitoring-stack.sh   (set MONSTACK_KEEP=1 to leave k3s running after a failure; needs docker, helm, yq, jq, kustomize, network; about 4 GB of memory)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/k3s.sh
. scripts/lib/k3s.sh

run="monstack-$$"
helm_img=${HELM_IMAGE:-alpine/helm:4.3.3}
busybox=busybox:1.37
base_hr=apps/base/prometheus/prometheus.hr.yaml
rule_files="apps/prod/blackbox-exporter/authentik-login.rules.yaml infrastructure/velero/maintenance.rules.yaml infrastructure/velero/backup-status.rules.yaml infrastructure/longhorn/disk-space.rules.yaml"
tmp=$(mktemp -d)
chmod 755 "$tmp"

fail() { echo "FAIL: $*" >&2; exit 1; }
info() { echo "INFO - $*"; }

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    kc get pods -A -o wide >&2 2>&1 || true
    kc get events -A --sort-by=.lastTimestamp >&2 2>&1 | tail -30 || true
    [ -z "${MONSTACK_KEEP:-}" ] || { echo "MONSTACK_KEEP is set: leaving container $run in place" >&2; return; }
  fi
  k3s_stop
  rm -rf "$tmp"
}
trap cleanup EXIT

# shellcheck disable=SC2016
subst() { sed -e 's/\${OAUTH_URL}/auth.example.test/g' -e 's/\${SECRET_DOMAIN}/example.test/g' -e 's/\${[A-Z_0-9]*}/dummy-value/g'; }

repo_version=$(yq '.spec.chart.spec.version' "$base_hr")
main_version=$(git show "origin/main:$base_hr" | yq '.spec.chart.spec.version')
info "installing $main_version, upgrading to $repo_version, rolling back to $main_version"

# --- charts and values, rendered as the render check does; only persistence is switched off (k3s has no Longhorn)
for v in "$main_version" "$repo_version"; do
  [ -d "$tmp/$v" ] && continue
  bash scripts/check-monitoring-render.sh --prepare "$v" "$tmp/$v"
  yq -i 'del(.alertmanager.alertmanagerSpec.storage) | del(.prometheus.prometheusSpec.storageSpec)' "$tmp/$v/values.yaml"
  helm show crds "$tmp/$v/kube-prometheus-stack" >"$tmp/$v/crds.yaml"
  mkdir -p "$tmp/$v/crds"
  (cd "$tmp/$v/crds" && yq -N 'select(.kind == "CustomResourceDefinition")' -s '"crd-" + $index' ../crds.yaml)
done
chmod -R a+rX "$tmp"

# --- cluster and fixtures
docker image inspect "$helm_img" >/dev/null 2>&1 || docker pull "$helm_img" >/dev/null 2>&1 || { sleep 5; docker pull "$helm_img" >/dev/null; } || fail "could not pull $helm_img"
# k3s evicts every pod once its disk has under about 1.5 GB free, and two chart versions of images need around 5 GB.
free_kb=$(docker run --rm "$busybox" df -Pk / | awk 'NR == 2 {print $4}')
[ "$free_kb" -ge 8000000 ] || fail "Docker has $((free_kb / 1024)) MB free, this test needs 8000 MB; free space with docker image prune"
k3s_start "$run"
docker exec "$run" mount --make-rshared / || true
docker exec "$run" cat /etc/rancher/k3s/k3s.yaml >"$tmp/kubeconfig"
chmod 644 "$tmp/kubeconfig"

helm_run() {
  docker run --rm --network "container:$run" -v "$tmp:/w:ro" -e KUBECONFIG=/w/kubeconfig "$helm_img" "$@"
}

gf_user="admin"
gf_pass=$(openssl rand -hex 16)
kc create secret generic grafana-secrets --from-literal=admin-user="$gf_user" --from-literal=admin-password="$gf_pass" >/dev/null
kc create secret generic grafana-auth-secrets --from-literal=GRAFANA_CLIENT_SECRET="$(openssl rand -hex 16)" >/dev/null
kc_stdin apply -f - <apps/base/prometheus/grafana-sidecar.role.yaml >/dev/null
kc_stdin apply -f - <apps/base/loki/loki-datasource.cm.yaml >/dev/null
kc run helper --image="$busybox" --restart=Never --command -- sleep 7200 >/dev/null
kc wait --for=condition=Ready pod/helper --timeout=300s >/dev/null

# --- Flux's CreateReplace: replace the target chart's CRDs (create the missing ones), then helm upgrade
apply_crds() {
  local f name
  for f in "$tmp/$1"/crds/*.yml; do
    name=$(yq '.metadata.name' "$f")
    if kc get crd "$name" >/dev/null 2>&1; then
      kc_stdin replace -f - <"$f" >/dev/null || fail "could not replace CRD $name"
    else
      kc_stdin create -f - <"$f" >/dev/null || fail "could not create CRD $name"
    fi
  done
  kc wait --for=condition=Established crd --all --timeout=60s >/dev/null
}

deploy() { # version install|upgrade
  info "$2 $1"
  apply_crds "$1"
  if [ "$2" = install ]; then
    for f in $rule_files; do subst <"$f" | kc_stdin apply -f - >/dev/null; done
  fi
  helm_run "$2" kube-prometheus-stack "/w/$1/kube-prometheus-stack" --namespace default --skip-crds \
    -f "/w/$1/values.yaml" --wait --timeout 10m >"$tmp/helm.out" 2>&1 || { tail -30 "$tmp/helm.out" >&2; fail "helm $2 of $1 failed"; }
}

# --- helpers
wait_for() { # seconds description command...
  local limit=$1 what=$2
  shift 2
  local end=$((SECONDS + limit))
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || fail "timed out waiting for $what"
    sleep 5
  done
}
in_cluster() { kc exec helper -- wget -q -T 10 -O - "$@"; }
prom_get() { in_cluster "http://kube-prometheus-stack-prometheus:9090$1"; }
am_get() { in_cluster "http://kube-prometheus-stack-alertmanager:9093$1"; }
gf_get() { in_cluster --header "Authorization: Basic $(printf '%s:%s' "$gf_user" "$gf_pass" | base64 | tr -d '\n')" "http://kube-prometheus-stack-grafana:80$1"; }

workloads_ready() {
  kc get deploy,statefulset,daemonset -o json | jq -e '
    ([.items[] | select(.kind == "Deployment" or .kind == "StatefulSet")
      | select((.status.readyReplicas // 0) != (.spec.replicas // 1) or (.status.updatedReplicas // 0) != (.spec.replicas // 1))] | length) == 0
    and ([.items[] | select(.kind == "DaemonSet") | select((.status.numberReady // 0) != .status.desiredNumberScheduled or .status.desiredNumberScheduled == 0)] | length) == 0
    and ([.items[] | select(.kind == "StatefulSet")] | length) >= 2' >/dev/null
}

crds_at() { # version
  local want
  want=$(yq -N '.metadata.annotations["operator.prometheus.io/version"]' "$tmp/$1"/crds/*.yml | sort -u)
  [ "$(echo "$want" | wc -l)" -eq 1 ] && [ "$want" != null ] || fail "the chart's CRDs carry no single operator version: $want"
  kc get crd -o json | jq -e --arg v "$want" '
    [.items[] | select(.spec.group == "monitoring.coreos.com")] as $c
    | ($c | length) > 0 and all($c[]; .metadata.annotations["operator.prometheus.io/version"] == $v)' >/dev/null ||
    fail "the installed CRDs do not all carry operator version $want"
  echo "$want"
}

rules_healthy() {
  prom_get /api/v1/rules | jq -e '[.data.groups[].rules[]] as $r | ($r | length) > 0 and all($r[]; .health == "ok")' >/dev/null
}
repo_alerts_loaded() {
  local want
  want=$(for f in $rule_files; do yq -r '.spec.groups[].rules[] | select(has("alert")) | .alert' "$f"; done | jq -R . | jq -s .)
  prom_get /api/v1/rules | jq -e --argjson want "$want" '[.data.groups[].rules[].name] as $have | all($want[]; . as $a | $have | index($a) != null)' >/dev/null
}
watchdog_firing() { am_get /api/v2/alerts | jq -e 'any(.[]; .labels.alertname == "Watchdog" and .status.state == "active")' >/dev/null; }
email_route() { am_get /api/v2/status | jq -e '.config.original | test("receiver: email-default")' >/dev/null; }
datasources_listed() { gf_get /api/datasources | jq -e '[.[].name] | index("Prometheus") != null and index("Loki") != null' >/dev/null; }
dashboards_listed() {
  local chart_n total
  chart_n=$(kc get configmap -l grafana_dashboard -o json | jq '[.items[].data | length] | add')
  total=$((chart_n + $(yq '.grafana.dashboards.default | length' "$tmp/$repo_version/values.yaml")))
  gf_get '/api/search?type=dash-db&limit=5000' | jq -e --argjson n "$total" 'length == $n' >/dev/null
}
reload_name=
reload_listed() { gf_get /api/datasources | jq -e --arg n "$reload_name" 'any(.[]; .name == $n)' >/dev/null; }

# A datasource ConfigMap is only picked up by the sidecar's reload call, so this proves the reload itself.
check_reload() {
  reload_name="reload-$1-$(openssl rand -hex 4)"
  kc_stdin apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $reload_name
  namespace: default
  labels:
    grafana_datasource: "1"
data:
  $reload_name.yaml: |
    apiVersion: 1
    datasources:
      - name: $reload_name
        type: prometheus
        access: proxy
        url: http://kube-prometheus-stack-prometheus:9090
EOF
  wait_for 90 "the sidecar to reload Grafana and list datasource $reload_name" reload_listed
  kc delete configmap "$reload_name" >/dev/null
}

check_stack() { # stage version slug
  local op
  wait_for 600 "every workload to be ready" workloads_ready
  op=$(crds_at "$2")
  echo "PASS $1: every workload is ready and the CRDs carry operator version $op"
  wait_for 300 "every rule to evaluate healthy" rules_healthy
  wait_for 120 "the repo's alert names in Prometheus" repo_alerts_loaded
  wait_for 300 "Watchdog to fire in Alertmanager" watchdog_firing
  echo "PASS $1: rules are healthy, the repo's alerts are loaded and Watchdog reaches Alertmanager"
  wait_for 120 "the email-default route" email_route
  echo "PASS $1: the Alertmanager config has the email-default route"
  wait_for 300 "the Prometheus and Loki datasources" datasources_listed
  wait_for 300 "the chart's and the five external dashboards" dashboards_listed
  echo "PASS $1: Grafana lists both datasources and every dashboard"
  check_reload "$3"
  echo "PASS $1: the sidecar reload makes a new datasource appear"
}

deploy "$main_version" install
check_stack "on $main_version" "$main_version" install
deploy "$repo_version" upgrade
check_stack "after the upgrade to $repo_version" "$repo_version" upgrade
deploy "$main_version" upgrade
check_stack "after the rollback to $main_version" "$main_version" rollback

echo PASS
