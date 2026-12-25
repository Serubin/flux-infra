#!/usr/bin/env bash

# Renders kube-prometheus-stack at the repo version with the prod values and checks the chart, rules, Alertmanager config and dashboards.
# usage: scripts/check-monitoring-render.sh   |   --prepare VERSION DIR  (writes DIR/chart and DIR/values.yaml only)   (needs helm, yq, jq, kustomize, docker, network; no cluster)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

base_hr=apps/base/prometheus/prometheus.hr.yaml
prod_hr=apps/prod/prometheus/prometheus.hr.yaml
k8s_version=1.35.9
kubeconform_img=ghcr.io/yannh/kubeconform:v0.7.0
rule_files="apps/prod/blackbox-exporter/authentik-login.rules.yaml infrastructure/velero/maintenance.rules.yaml infrastructure/velero/backup-status.rules.yaml infrastructure/longhorn/disk-space.rules.yaml"

fail() { echo "FAIL: $*" >&2; exit 1; }
info() { echo "INFO - $*"; }

# Same path and flags as the prod-apps Kustomization; Flux's substitution is a sed with test values.
# shellcheck disable=SC2016
subst() {
  sed -e 's/\${OAUTH_URL}/auth.example.test/g' -e 's/\${SECRET_DOMAIN}/example.test/g' \
    -e 's/\${NOREPLY_SEND_EMAIL}/alerts@example.test/g' -e 's/\${NOREPLY_AUTH_EMAIL}/alerts@example.test/g' \
    -e 's/\${[A-Z_0-9]*}/dummy-value/g'
}

# prepare VERSION DIR: pull the chart and write the HelmRelease values with every valuesFrom filled with a test value.
prepare() {
  local version=$1 d=$2 url n i path val
  mkdir -p "$d"
  kustomize build apps/prod --load-restrictor=LoadRestrictionsNone | subst | yq 'select(.kind == "HelmRelease" and .metadata.name == "kube-prometheus-stack")' >"$d/hr.yaml"
  [ -s "$d/hr.yaml" ] || fail "HelmRelease kube-prometheus-stack not found in apps/prod"
  url=$(yq -N -r 'select(.metadata.name == "prometheus-charts") | .spec.url' charts/*.chart.yaml | grep -v '^$' | head -n 1)
  case "$url" in oci://*) ;; *) fail "unexpected chart source $url" ;; esac
  helm pull "$url/kube-prometheus-stack" --version "$version" --untar --untardir "$d" >/dev/null
  yq '.spec.values // {}' "$d/hr.yaml" >"$d/values.yaml"
  n=$(yq '(.spec.valuesFrom // []) | length' "$d/hr.yaml")
  i=0
  while [ "$i" -lt "$n" ]; do
    path=$(yq -r ".spec.valuesFrom[$i].targetPath" "$d/hr.yaml")
    case "$path" in *.to) val=oncall@example.test ;; *) val=dummy-value ;; esac
    VAL=$val yq -i ".$path = strenv(VAL)" "$d/values.yaml"
    i=$((i + 1))
  done
}

if [ "${1:-}" = --prepare ]; then
  [ "$#" -eq 3 ] || fail "usage: $0 --prepare VERSION DIR"
  prepare "$2" "$3"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

repo_version=$(yq '.spec.chart.spec.version' "$base_hr")
[ "$(yq '.spec.chart.spec.version' "$prod_hr")" = "$repo_version" ] || fail "the base and prod HelmReleases pin different chart versions"
main_version=$(git show "origin/main:$base_hr" | yq '.spec.chart.spec.version')
info "chart $repo_version, main is on $main_version"

render() { # version dir
  prepare "$1" "$2"
  helm lint "$2/kube-prometheus-stack" -f "$2/values.yaml" >"$2/lint.txt" 2>&1 || { cat "$2/lint.txt" >&2; fail "helm lint failed at $1"; }
  helm template kube-prometheus-stack "$2/kube-prometheus-stack" --namespace default --skip-crds \
    --kube-version "$k8s_version" -f "$2/values.yaml" >"$2/rendered.yaml"
}

render "$repo_version" "$work/repo"
if [ "$main_version" = "$repo_version" ]; then
  main_dir=$work/repo
else
  render "$main_version" "$work/main"
  main_dir=$work/main
fi
echo "PASS helm lint and helm template at $repo_version"

# --- manifests against the Kubernetes schemas; kinds with no schema (the operator's) are skipped
chmod -R a+rX "$work"
docker run --rm -v "$work/repo:/w:ro" "$kubeconform_img" -strict -ignore-missing-schemas \
  -kubernetes-version "$k8s_version" -summary /w/rendered.yaml >"$work/kubeconform.txt" 2>&1 || { cat "$work/kubeconform.txt" >&2; fail "kubeconform rejected the render"; }
tail -n 1 "$work/kubeconform.txt"

# --- tools from the non-distroless tag of the version the chart renders
prom_img=$(yq -N -r 'select(.kind == "Prometheus") | .spec.image' "$work/repo/rendered.yaml")
am_img=$(yq -N -r 'select(.kind == "Alertmanager") | .spec.image' "$work/repo/rendered.yaml")
prom_img=${prom_img%-distroless}
am_img=${am_img%-distroless}
[ -n "$prom_img" ] && [ -n "$am_img" ] || fail "could not read the Prometheus and Alertmanager images from the render"
info "promtool from $prom_img, amtool from $am_img"
for img in "$prom_img" "$am_img"; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img" >/dev/null 2>&1 || { sleep 5; docker pull "$img" >/dev/null; } || fail "could not pull $img"
done

# --- promtool over the chart's rules and the repo's four rule files
mkdir -p "$work/rules"
(cd "$work/rules" && yq -N 'select(.kind == "PrometheusRule") | .spec' -s '"chart-" + $index' "$work/repo/rendered.yaml")
for f in $rule_files; do
  [ "$(yq '.kind' "$f")" = PrometheusRule ] || fail "$f is not a PrometheusRule"
  yq '.spec' "$f" | subst >"$work/rules/repo-$(basename "$f")"
done
chmod -R a+rX "$work"
rule_args=()
for f in "$work"/rules/*; do rule_args+=("/rules/$(basename "$f")"); done
[ "${#rule_args[@]}" -gt 4 ] || fail "found too few rule files: ${#rule_args[@]}"
docker run --rm -v "$work/rules:/rules:ro" --entrypoint promtool "$prom_img" check rules "${rule_args[@]}" >"$work/promtool.txt" 2>&1 || { cat "$work/promtool.txt" >&2; fail "promtool rejected the rules"; }
echo "PASS promtool accepts ${#rule_args[@]} rule files"

# --- amtool over the Alertmanager config the operator would mount
mkdir -p "$work/am"
yq -N -r 'select(.kind == "Secret" and (.metadata.name | test("alertmanager"))) | .data["alertmanager.yaml"]' "$work/repo/rendered.yaml" | grep -v '^$' | base64 -d >"$work/am/alertmanager.yaml"
[ -s "$work/am/alertmanager.yaml" ] || fail "no Alertmanager config in the render"
yq -e '.route.receiver == "email-default"' "$work/am/alertmanager.yaml" >/dev/null || fail "the Alertmanager config lost the email-default route"
chmod -R a+rX "$work"
docker run --rm -v "$work/am:/am:ro" --entrypoint amtool "$am_img" check-config /am/alertmanager.yaml >"$work/amtool.txt" 2>&1 || { cat "$work/amtool.txt" >&2; fail "amtool rejected the Alertmanager config"; }
echo "PASS amtool accepts the Alertmanager config"

# --- every alert at main's version is still there at the repo version
alerts() { yq -N -r 'select(.kind == "PrometheusRule") | .spec.groups[].rules[] | select(has("alert")) | .alert' "$1/rendered.yaml" | sort -u; }
alerts "$main_dir" >"$work/alerts.main"
alerts "$work/repo" >"$work/alerts.repo"
[ "$(wc -l <"$work/alerts.main")" -gt 50 ] || fail "found too few alerts at $main_version"
lost=$(comm -23 "$work/alerts.main" "$work/alerts.repo")
[ -z "$lost" ] || fail "alerts at $main_version that are gone at $repo_version: $(echo "$lost" | tr '\n' ' ')"
echo "PASS all $(wc -l <"$work/alerts.main" | tr -d ' ') alert names at $main_version are present at $repo_version ($(wc -l <"$work/alerts.repo" | tr -d ' ') now)"

# --- the five external dashboards are in the download step
yq -N -r 'select(.kind == "ConfigMap") | .data["download_dashboards.sh"] // ""' "$work/repo/rendered.yaml" >"$work/download.sh"
dashboards=$(yq -r '.grafana.dashboards.default | keys | .[]' "$work/repo/values.yaml")
[ "$(echo "$dashboards" | wc -l)" -ge 5 ] || fail "the values define fewer than five external dashboards"
for dash in $dashboards; do
  grep -qF -- "/dashboards/default/$dash.json" "$work/download.sh" || fail "dashboard $dash is not in the download step"
done
echo "PASS all $(echo "$dashboards" | wc -l | tr -d ' ') external dashboards are in the download step"

echo PASS
