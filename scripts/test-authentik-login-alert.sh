#!/usr/bin/env bash

# Proves the Authentik login alert against a real Authentik behind Traefik, Prometheus, Alertmanager and a mail sink.
# usage: scripts/test-authentik-login-alert.sh   (set AKALERT_KEEP=1 to leave the stack running after a failure; needs docker, yq, jq, curl, openssl, helm, kustomize, python3; about 2 GB of memory)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

run="akalert-$$"
net="$run-net"
tmp=$(mktemp -d)
chmod 755 "$tmp"
dom=example.test
auth_host=auth.$dom

fail() { echo "FAIL: $*" >&2; exit 1; }
info() { echo "INFO - $*"; }

cleanup() {
  local rc=$?
  [ "$rc" -eq 0 ] || [ -z "${AKALERT_KEEP:-}" ] || { echo "AKALERT_KEEP is set: leaving containers labelled akalert=$run and network $net in place" >&2; return; }
  if [ "$rc" -ne 0 ]; then
    for c in server worker traefik prometheus alertmanager blackbox; do
      echo "--- last log lines of $c" >&2
      docker logs --tail 25 "$run-$c" >&2 2>&1 || true
    done
  fi
  docker ps -aq --filter "label=akalert=$run" | xargs docker rm -f -v >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# A fake domain and fake mail addresses stand in for the values the cluster substitutes.
# shellcheck disable=SC2016
subst() {
  sed -e "s/\${OAUTH_URL}/$auth_host/g" -e "s/\${SECRET_DOMAIN}/$dom/g" \
    -e 's/\${NOREPLY_SEND_EMAIL}/alerts@example.test/g' -e 's/\${NOREPLY_AUTH_EMAIL}/alerts@example.test/g'
}

# Versions come from the repo: the prod image pin if there is one, else the chart version.
ak_tag=$(yq '.spec.values.global.image.tag // ""' apps/prod/authentik/authentik.hr.yaml)
[ -n "$ak_tag" ] || ak_tag=$(yq '.spec.chart.spec.version' apps/base/authentik/authentik.hr.yaml)
ak_img=ghcr.io/goauthentik/server:$ak_tag
traefik_img=$(yq -N 'select(.kind == "DaemonSet") | .spec.template.spec.containers[0].image' infrastructure/ingress/traefik/traefik.yaml)
pg_img=postgres:18-alpine
mail_img=axllent/mailpit:latest
busybox=busybox:1.37

bb_hr=apps/base/blackbox-exporter/blackbox-exporter.hr.yaml
yq '.spec.values' "$bb_hr" >"$tmp/bb-values.yaml"
helm template blackbox-exporter oci://ghcr.io/prometheus-community/charts/prometheus-blackbox-exporter \
  --version "$(yq '.spec.chart.spec.version' "$bb_hr")" -f "$tmp/bb-values.yaml" >"$tmp/bb-chart.yaml"
bb_img=$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$tmp/bb-chart.yaml")

# Prometheus and Alertmanager as the chart at the repo version renders them.
bash scripts/check-monitoring-render.sh --prepare "$(yq '.spec.chart.spec.version' apps/base/prometheus/prometheus.hr.yaml)" "$tmp/chart"
helm template kube-prometheus-stack "$tmp/chart/kube-prometheus-stack" --namespace default --skip-crds -f "$tmp/chart/values.yaml" >"$tmp/chart/rendered.yaml"
prom_img=$(yq -N -r 'select(.kind == "Prometheus") | .spec.image' "$tmp/chart/rendered.yaml")
am_img=$(yq -N -r 'select(.kind == "Alertmanager") | .spec.image' "$tmp/chart/rendered.yaml")
[ -n "$prom_img" ] && [ -n "$am_img" ] || fail "could not read the Prometheus and Alertmanager images from the chart"

info "Authentik $ak_tag behind $traefik_img, exporter $bb_img, Prometheus $prom_img, Alertmanager $am_img"
for img in "$ak_img" "$traefik_img" "$prom_img" "$am_img" "$pg_img" "$mail_img" "$busybox" "$bb_img"; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img" >/dev/null 2>&1 || { sleep 5; docker pull "$img" >/dev/null; } || fail "could not pull $img"
done

docker network create "$net" >/dev/null
d() { docker run -d --label "akalert=$run" --network "$net" "$@" >/dev/null; }

# --- certificates: one the exporter trusts, one it has never seen
mkdir -p "$tmp/certs" "$tmp/dyn" "$tmp/ca"
san="DNS:$auth_host,DNS:grafana.$dom,DNS:prometheus.$dom"
for c in good bad; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$auth_host" -addext "subjectAltName=$san" \
    -keyout "$tmp/certs/$c.key" -out "$tmp/certs/$c.crt" 2>/dev/null
done
cp "$tmp/certs/good.crt" "$tmp/ca/ca.pem"
use_cert() { # good|bad
  printf 'tls:\n  certificates:\n    - certFile: /certs/%s.crt\n      keyFile: /certs/%s.key\n' "$1" "$1" >"$tmp/tls.yml"
  chmod 644 "$tmp/tls.yml"
  mv "$tmp/tls.yml" "$tmp/dyn/tls.yml"
}
use_cert good

# --- Postgres, with a non-superuser owner as in prod
d --name "$run-pg" --network-alias postgres --network-alias authentik-postgresql-cnpg-cluster-rw \
  -e POSTGRES_PASSWORD=superpw "$pg_img"
for _ in $(seq 1 60); do
  docker exec "$run-pg" psql -h 127.0.0.1 -U postgres -c "CREATE ROLE authentik LOGIN PASSWORD 'testpw'" \
    -c "CREATE DATABASE authentik OWNER authentik" >/dev/null 2>&1 && break
  sleep 2
done
psql_ak() { docker exec -e PGPASSWORD=testpw "$run-pg" psql -h 127.0.0.1 -U authentik -d authentik -v ON_ERROR_STOP=1 -At "$@"; }
psql_ak -c 'select 1' >/dev/null || fail "postgres did not start"

# --- blueprints from the repo; the embedded outpost keeps only the provider this test creates
mkdir -p "$tmp/blueprints"
cm_data() { yq '.data | to_entries | .[0].value' "$1" | subst; }
for n in flows grafana prometheus; do cm_data "apps/prod/authentik/blueprints/$n/$n.blueprint.yaml" >"$tmp/blueprints/$n.yaml"; done
cm_data apps/prod/authentik/blueprints/embedded-outpost/embedded-outpost.blueprint.yaml |
  grep -vE 'ops-forward-auth|alertmanager-forward-auth|watcher-forward-auth' >"$tmp/blueprints/embedded-outpost.yaml"

ak_env=(
  -e "AUTHENTIK_SECRET_KEY=$(openssl rand -hex 32)"
  -e AUTHENTIK_POSTGRESQL__HOST=postgres -e AUTHENTIK_POSTGRESQL__USER=authentik
  -e AUTHENTIK_POSTGRESQL__NAME=authentik -e AUTHENTIK_POSTGRESQL__PASSWORD=testpw
  -e AUTHENTIK_ERROR_REPORTING__ENABLED=false -e AUTHENTIK_DISABLE_UPDATE_CHECK=true
  -e AUTHENTIK_DISABLE_STARTUP_ANALYTICS=true -e GRAFANA_CLIENT_SECRET=not-a-real-secret
  -v "$tmp/blueprints:/blueprints/custom:ro"
)

# --- Traefik with the repo's forwardAuth settings, pointed at the local server
yq -N 'select(.kind == "Middleware" and .metadata.namespace == "default") | .spec.forwardAuth
  | .address = "http://authentik-server:9000/outpost.goauthentik.io/auth/traefik"' \
  infrastructure/ingress/traefik/authentik.middleware.yaml >"$tmp/forwardauth.yaml"
cat >"$tmp/routes.base.yml" <<EOF
http:
  routers:
    authentik:
      rule: Host(\`$auth_host\`)
      service: authentik
      tls: {}
    outpost:
      rule: Host(\`prometheus.$dom\`) && PathPrefix(\`/outpost.goauthentik.io\`)
      service: authentik
      tls: {}
    prometheus:
      rule: Host(\`prometheus.$dom\`)
      service: stub
      middlewares: [forwardauth-authentik]
      tls: {}
  middlewares:
    forwardauth-authentik:
      forwardAuth: {}
  services:
    authentik:
      loadBalancer:
        servers:
          - url: http://authentik-server:9000
    stub:
      loadBalancer:
        servers:
          - url: http://$run-stub:80
EOF
yq ".http.middlewares.forwardauth-authentik.forwardAuth = load(\"$tmp/forwardauth.yaml\")" "$tmp/routes.base.yml" >"$tmp/dyn/routes.yml"

# --- Prometheus config: one scrape job per Probe, labelled with the Probe's job name and check
probes=apps/prod/blackbox-exporter/authentik-login.probes.yaml
mkdir -p "$tmp/prom"
yq -N -o=json -I=0 'select(.kind == "Probe") | .spec as $s | {
  "job_name": ("probe-" + $s.targets.staticConfig.labels.check),
  "metrics_path": "/probe",
  "params": {"module": [$s.module]},
  "static_configs": [{"targets": $s.targets.staticConfig.static, "labels": $s.targets.staticConfig.labels}],
  "relabel_configs": [
    {"source_labels": ["__address__"], "target_label": "__param_target"},
    {"source_labels": ["__param_target"], "target_label": "instance"},
    {"target_label": "__address__", "replacement": "blackbox:9115"},
    {"target_label": "job", "replacement": $s.jobName}]}' "$probes" | subst | jq -s '{
  "global": {"scrape_interval": "10s", "scrape_timeout": "9s", "evaluation_interval": "5s"},
  "rule_files": ["/etc/prom/rules.yml"],
  "alerting": {"alertmanagers": [{"static_configs": [{"targets": ["alertmanager:9093"]}]}]},
  "scrape_configs": .}' >"$tmp/prom/prometheus.yml"
# Only this copy of the rule shortens the 10-minute hold.
yq '.spec' apps/prod/blackbox-exporter/authentik-login.rules.yaml | subst | sed 's/^\( *for: \)10m$/\115s/' >"$tmp/prom/rules.yml"
grep -q 'for: 15s' "$tmp/prom/rules.yml" || fail "the test copy of the rule was not shortened"

# --- Alertmanager config from the prod release, pointed at the mail sink
mkdir -p "$tmp/am"
yq '.spec.values.alertmanager.config
  | .global.smtp_smarthost = "mailpit:1025" | .global.smtp_require_tls = false | del(.global.smtp_auth_username)
  | .receivers[0].email_configs[0].to = "oncall@example.test"' apps/prod/prometheus/prometheus.hr.yaml | subst >"$tmp/am/alertmanager.yml"

# --- exporter config from the repo's modules
yq '{"modules": .spec.values.config.modules}' "$bb_hr" >"$tmp/blackbox.yaml"
chmod -R a+rX "$tmp"

d --name "$run-stub" "$busybox" httpd -f -p 80 -h /tmp
d --name "$run-server" --network-alias authentik-server "${ak_env[@]}" "$ak_img" server
d --name "$run-worker" "${ak_env[@]}" "$ak_img" worker
d --name "$run-traefik" --network-alias "$auth_host" --network-alias "grafana.$dom" --network-alias "prometheus.$dom" \
  -v "$tmp/dyn:/dyn:ro" -v "$tmp/certs:/certs:ro" \
  "$traefik_img" --entrypoints.websecure.address=:443 --providers.file.directory=/dyn --providers.file.watch=true
d --name "$run-blackbox" --network-alias blackbox -e SSL_CERT_FILE=/ca/ca.pem \
  -v "$tmp/blackbox.yaml:/config/blackbox.yaml:ro" -v "$tmp/ca:/ca:ro" "$bb_img" --config.file=/config/blackbox.yaml
d --name "$run-mailpit" --network-alias mailpit -p 127.0.0.1::8025 "$mail_img"
d --name "$run-alertmanager" --network-alias alertmanager -p 127.0.0.1::9093 -v "$tmp/am:/etc/am:ro" \
  "$am_img" --config.file=/etc/am/alertmanager.yml --storage.path=/alertmanager
d --name "$run-prometheus" --network-alias prometheus -p 127.0.0.1::9090 -v "$tmp/prom:/etc/prom:ro" \
  "$prom_img" --config.file=/etc/prom/prometheus.yml --storage.tsdb.path=/prometheus

hostport() { docker port "$run-$1" "$2/tcp" | head -1 | sed 's/^0.0.0.0/127.0.0.1/'; }
prom=$(hostport prometheus 9090)
am=$(hostport alertmanager 9093)
mail=$(hostport mailpit 8025)

# --- helpers
wait_for() { # seconds description command...
  local limit=$1 what=$2
  shift 2
  local end=$((SECONDS + limit))
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || fail "timed out waiting for $what"
    sleep 3
  done
}
query() { curl -fsS --get --data-urlencode "query=$1" "http://$prom/api/v1/query" | jq -r '.data.result[0].value[1] // empty'; }
probe_value() { query "probe_success{job=\"authentik-login\",check=\"$1\"}"; }
all_fail() { [ "$(query 'count(probe_success{job="authentik-login"} == 0)')" = 5 ]; }
all_pass() { [ "$(query 'count(probe_success{job="authentik-login"} == 1)')" = 5 ]; }
check_fails() { [ "$(probe_value "$1")" = 0 ]; }
alert_sent() { curl -fsS "http://$am/api/v2/alerts?active=true" | jq -e --arg c "$1" 'any(.[]; .labels.alertname == "AuthentikLoginBroken" and .labels.check == $c)' >/dev/null; }
health_ok() {
  local p
  for p in live ready; do docker exec "$run-stub" wget -q -O /dev/null "http://authentik-server:9000/-/health/$p/" 2>/dev/null || return 1; done
}
ak_shell() { docker exec -i "$run-worker" ak shell -c "$1" >/dev/null 2>"$tmp/shell.err" || { cat "$tmp/shell.err" >&2; fail "ak shell failed"; }; }
clear_cache() { ak_shell 'from django.core.cache import cache; cache.clear()'; }

# expect_break <check> <what>: the health endpoints still answer, the check fails, the alert reaches Alertmanager.
expect_break() {
  wait_for 120 "$2: check $1 to fail" check_fails "$1"
  wait_for 30 "$2: both health endpoints to answer, or this is not the case under test" health_ok
  wait_for 120 "$2: the alert for $1" alert_sent "$1"
  echo "PASS $2 ($1 failed and alerted while both health endpoints answered)"
}
recovered() { wait_for 300 "all five checks to pass again" all_pass; }

# --- healthy
info "waiting for Authentik to start and apply the blueprints"
wait_for 300 "the server to answer" health_ok
# Discovery applies the files in no fixed order, and a file that fails stays failed until the next scheduled run.
apply_blueprints() {
  local n
  for n in flows grafana prometheus embedded-outpost; do
    docker exec "$run-worker" ak apply_blueprint "/blueprints/custom/$n.yaml" >/dev/null 2>&1 || return 1
  done
}
wait_for 600 "the blueprints to apply" apply_blueprints
# A fresh database leaves the provider's grant types empty; prod's were filled by an upgrade.
ak_shell 'from authentik.providers.oauth2.models import OAuth2Provider; p=OAuth2Provider.objects.get(client_id="grafana"); p.grant_types=["authorization_code","refresh_token"]; p.save()'
wait_for 420 "all five checks to pass" all_pass
echo "PASS healthy: all five checks pass"

info "a server restart"
docker restart "$run-server" >/dev/null
recovered
echo "PASS all five checks pass again within 5 minutes of a server restart"

# --- broken login, healthy health endpoints
info "broken login flow"
ak_shell 'from authentik.flows.models import FlowStageBinding; FlowStageBinding.objects.filter(target__slug="authentication-flow", order=10).delete()'
clear_cache
expect_break login-flow "broken login flow"

info "the email carries the whole runbook"
mail_arrived() { curl -fsS "http://$mail/api/v1/messages" | jq -e '.messages | length > 0' >/dev/null; }
wait_for 180 "the alert email" mail_arrived
msg_id=$(curl -fsS "http://$mail/api/v1/messages" | jq -r '.messages[0].ID')
curl -fsS "http://$mail/api/v1/message/$msg_id" >"$tmp/mail.json"
curl -fsS "http://$am/api/v2/alerts?active=true" | jq '[.[] | select(.labels.alertname == "AuthentikLoginBroken" and .labels.check == "login-flow")][0].annotations' >"$tmp/annotations.json"
python3 -I - "$tmp/mail.json" "$tmp/annotations.json" "$auth_host" <<'PY' || fail "the email does not stand alone"
import html, json, re, sys
mail, ann, auth = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), sys.argv[3]
text = mail.get("Text") or ""
raw = mail.get("HTML") or ""
body = re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", raw)) + " " + text)
want = {"summary", "description", "note", "step_1_check", "step_2_look", "step_3_undo", "step_4_if_still_broken", "runbook_url"}
assert want <= set(ann), "missing annotations: %s" % (want - set(ann))
for k, v in ann.items():
    assert re.sub(r"\s+", " ", v) in body, "annotation %s is not in the email in full" % k
ok = ("https://github.com/", "https://%s/if/flow/authentication-flow/" % auth)
for k, v in ann.items():
    for url in re.findall(r"https?://[^\s)\"']+", v):
        assert url.startswith(ok), "annotation %s links outside GitHub and the login page: %s" % (k, url)
print("annotations in the email: %d, all links are on GitHub or the login page" % len(ann))
PY
echo "PASS the email carries every annotation in full and links only to GitHub and the login page"
docker exec "$run-worker" ak apply_blueprint /blueprints/custom/flows.yaml >/dev/null || fail "could not re-apply the flows blueprint"
clear_cache
recovered

info "login page not served"
cat >"$tmp/dyn/broken-page.yml" <<EOF
http:
  routers:
    broken-page:
      rule: Host(\`$auth_host\`) && PathPrefix(\`/if/flow/\`)
      priority: 1000
      service: stub
      tls: {}
EOF
chmod 644 "$tmp/dyn/broken-page.yml"
expect_break login-page "broken login page"
rm "$tmp/dyn/broken-page.yml"
recovered

info "broken Grafana provider"
ak_shell 'from authentik.providers.oauth2.models import OAuth2Provider; p=OAuth2Provider.objects.get(client_id="grafana"); p.grant_types=[]; p.save()'
expect_break oidc-authorize "broken Grafana provider"
[ "$(probe_value oidc-discovery)" = 1 ] || fail "oidc-discovery should still pass with a broken provider"
ak_shell 'from authentik.providers.oauth2.models import OAuth2Provider; p=OAuth2Provider.objects.get(client_id="grafana"); p.grant_types=["authorization_code","refresh_token"]; p.save()'
recovered

info "outpost without a provider for the host"
ak_shell 'from authentik.outposts.models import Outpost; from authentik.providers.proxy.models import ProxyProvider; Outpost.objects.get(name="authentik Embedded Outpost").providers.remove(ProxyProvider.objects.get(name="prometheus-forward-auth"))'
expect_break forward-auth "outpost without a provider for the host"
for c in login-flow login-page oidc-discovery oidc-authorize; do [ "$(probe_value "$c")" = 1 ] || fail "only forward-auth should fail, but $c did"; done
echo "PASS only forward-auth failed"
ak_shell 'from authentik.outposts.models import Outpost; from authentik.providers.proxy.models import ProxyProvider; Outpost.objects.get(name="authentik Embedded Outpost").providers.add(ProxyProvider.objects.get(name="prometheus-forward-auth"))'
recovered

info "an untrusted certificate"
use_cert bad
wait_for 120 "every check to fail on the untrusted certificate" all_fail
wait_for 120 "the alert" alert_sent forward-auth
echo "PASS an untrusted certificate fails all five checks and alerts"
use_cert good
recovered

info "a stopped database"
docker stop "$run-pg" >/dev/null
wait_for 120 "the login flow check to fail without the database" check_fails login-flow
wait_for 120 "the alert" alert_sent login-flow
echo "PASS a stopped database fails the checks and alerts"
docker start "$run-pg" >/dev/null
wait_for 60 "postgres" psql_ak -c 'select 1'
docker restart "$run-server" "$run-worker" >/dev/null
recovered

# --- the README's restore, against this database
info "restore"
readme=apps/prod/blackbox-exporter/README.md
awk '/^ *```sh authentik-restore$/ {on=1; next} on && /^ *```$/ {exit} on {sub(/^   /, ""); print}' "$readme" >"$tmp/restore.sh"
[ -s "$tmp/restore.sh" ] || fail "no authentik-restore block in the README"
chmod 644 "$tmp/restore.sh"
mkdir -p "$tmp/secrets"
printf '%s' testpw >"$tmp/secrets/password"
chmod -R a+rX "$tmp"

docker exec -e PGPASSWORD=testpw "$run-pg" pg_dump -h 127.0.0.1 -U authentik -Fc -f /tmp/before.dump authentik
d --name "$run-helper" --user 70:70 -v "$tmp/secrets:/secrets/authentik:ro" -v "$tmp/restore.sh:/restore.sh:ro" "$pg_img" sleep 3600
docker cp "$run-pg:/tmp/before.dump" "$tmp/before.dump"
chmod 644 "$tmp/before.dump"
docker cp "$tmp/before.dump" "$run-helper:/tmp/authentik-restore.dump"
users_before=$(psql_ak -c 'select count(*) from authentik_core_user')
apps_before=$(psql_ak -c 'select count(*) from authentik_core_application')
schemas_before=$(psql_ak -c "select string_agg(nspname, ',' order by nspname) from pg_namespace where nspname not like 'pg\\_%' and nspname <> 'information_schema'")

info "a newer version adds a table linked to an old one and changes data"
docker stop "$run-server" "$run-worker" >/dev/null
psql_ak -c 'CREATE TABLE authentik_added_later (id serial primary key, user_id integer REFERENCES authentik_core_user(id))' \
  -c 'INSERT INTO authentik_added_later (user_id) SELECT id FROM authentik_core_user LIMIT 1' \
  -c "UPDATE authentik_core_application SET name = 'changed by a newer version' WHERE slug = 'grafana'" >/dev/null

info "a damaged dump changes nothing"
head -c 20000 "$tmp/before.dump" >"$tmp/damaged.dump"
docker cp "$tmp/damaged.dump" "$run-helper:/tmp/authentik-restore.dump"
if docker exec "$run-helper" sh /restore.sh >"$tmp/restore.out" 2>&1; then fail "a damaged dump restored without an error"; fi
[ "$(psql_ak -c "select count(*) from information_schema.tables where table_name = 'authentik_added_later'")" = 1 ] || fail "a damaged dump changed the database"
[ "$(psql_ak -c "select name from authentik_core_application where slug = 'grafana'")" = "changed by a newer version" ] || fail "a damaged dump changed the data"
echo "PASS a damaged dump stops and the database is untouched"

info "the older dump over the changed database"
docker cp "$tmp/before.dump" "$run-helper:/tmp/authentik-restore.dump"
docker exec "$run-helper" sh /restore.sh >"$tmp/restore.out" 2>&1 || { tail -20 "$tmp/restore.out" >&2; fail "the restore failed"; }
[ "$(psql_ak -c "select count(*) from information_schema.tables where table_name = 'authentik_added_later'")" = 0 ] || fail "the added table survived the restore"
[ "$(psql_ak -c 'select count(*) from authentik_core_user')" = "$users_before" ] || fail "the user count changed"
[ "$(psql_ak -c 'select count(*) from authentik_core_application')" = "$apps_before" ] || fail "the application count changed"
[ "$(psql_ak -c "select name from authentik_core_application where slug = 'grafana'")" = "Grafana" ] || fail "the application data was not restored"
[ "$(psql_ak -c "select string_agg(nspname, ',' order by nspname) from pg_namespace where nspname not like 'pg\\_%' and nspname <> 'information_schema'")" = "$schemas_before" ] || fail "the schemas differ after the restore"
echo "PASS the older dump came back over a database with an added linked table"

docker start "$run-server" "$run-worker" >/dev/null
recovered
echo "PASS login works again after the restore"

echo "All Authentik login alert checks passed."
