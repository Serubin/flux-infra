#!/usr/bin/env bash

# Signs in to the chart's Grafana through the repo's Authentik over https with the strict redirect, and checks role mapping and the Ops rules.
# usage: scripts/test-grafana-authentik-login.sh   (set GRAFLOGIN_KEEP=1 to leave the stack running after a failure; needs docker, yq, helm, kustomize, openssl, network; about 2 GB of memory)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

run="graflogin-$$"
net="$run-net"
tmp=$(mktemp -d)
chmod 755 "$tmp"
dom=example.test
auth_host=auth.$dom
graf_host=grafana.$dom

fail() { echo "FAIL: $*" >&2; exit 1; }
info() { echo "INFO - $*"; }

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -z "${GRAFLOGIN_KEEP:-}" ] || { echo "GRAFLOGIN_KEEP is set: leaving containers labelled graflogin=$run and network $net in place" >&2; return; }
    for c in server worker traefik grafana; do
      echo "--- last log lines of $c" >&2
      docker logs --tail 25 "$run-$c" >&2 2>&1 || true
    done
  fi
  docker ps -aq --filter "label=graflogin=$run" | xargs docker rm -f -v >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# The values the cluster substitutes: a fake domain, nothing else the two blueprints and the Grafana env use.
# shellcheck disable=SC2016
subst() { sed -e "s/\${OAUTH_URL}/$auth_host/g" -e "s/\${SECRET_DOMAIN}/$dom/g"; }

# Versions come from the repo, as in the other Authentik tests.
ak_tag=$(yq '.spec.values.global.image.tag // ""' apps/prod/authentik/authentik.hr.yaml)
[ -n "$ak_tag" ] || ak_tag=$(yq '.spec.chart.spec.version' apps/base/authentik/authentik.hr.yaml)
ak_img=ghcr.io/goauthentik/server:$ak_tag
traefik_img=$(yq -N 'select(.kind == "DaemonSet") | .spec.template.spec.containers[0].image' infrastructure/ingress/traefik/traefik.yaml)
pg_img=postgres:18-alpine

# --- Grafana as the chart at the repo version renders it
chart_version=$(yq '.spec.chart.spec.version' apps/base/prometheus/prometheus.hr.yaml)
bash scripts/check-monitoring-render.sh --prepare "$chart_version" "$tmp/chart"
helm template kube-prometheus-stack "$tmp/chart/kube-prometheus-stack" --namespace default --skip-crds -f "$tmp/chart/values.yaml" >"$tmp/chart/rendered.yaml"
yq -N 'select(.kind == "Deployment" and .metadata.name == "kube-prometheus-stack-grafana") | .spec.template.spec.containers[] | select(.name == "grafana")' \
  "$tmp/chart/rendered.yaml" >"$tmp/grafana-container.yaml"
yq -N 'select(.kind == "ConfigMap" and .metadata.name == "kube-prometheus-stack-grafana") | .data["grafana.ini"]' "$tmp/chart/rendered.yaml" >"$tmp/grafana.ini"
graf_img=$(yq '.image' "$tmp/grafana-container.yaml")
[ -s "$tmp/grafana.ini" ] && [ -n "$graf_img" ] && [ "$graf_img" != null ] || fail "could not read Grafana from the render"

# Generated per run, never printed.
client_secret=$(openssl rand -hex 24)
gf_admin_user="admin"
gf_admin_pass=$(openssl rand -hex 16)

# The rendered env, one -e per entry. Secret references take the generated values; any other reference is a surprise.
graf_env=()
while IFS= read -r entry; do
  name=$(echo "$entry" | yq '.name')
  if [ "$(echo "$entry" | yq 'has("value")')" = true ]; then
    graf_env+=(-e "$name=$(echo "$entry" | yq '.value')")
    continue
  fi
  ref=$(echo "$entry" | yq '.valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key')
  case "$ref" in
    grafana-auth-secrets/GRAFANA_CLIENT_SECRET) graf_env+=(-e "$name=$client_secret") ;;
    grafana-secrets/admin-user) graf_env+=(-e "$name=$gf_admin_user") ;;
    grafana-secrets/admin-password) graf_env+=(-e "$name=$gf_admin_pass") ;;
    *)
      [ "$name" = POD_IP ] || fail "Grafana env $name refers to $ref, which this test does not provide"
      ;;
  esac
done < <(yq -o=json -I=0 '.env[]' "$tmp/grafana-container.yaml")
# The one thing added: trust for the test CA.
graf_env+=(-e SSL_CERT_FILE=/ca/ca.pem)

info "Authentik $ak_tag and Grafana $graf_img (chart $chart_version) behind $traefik_img"
for img in "$ak_img" "$traefik_img" "$pg_img" "$graf_img"; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img" >/dev/null 2>&1 || { sleep 5; docker pull "$img" >/dev/null; } || fail "could not pull $img"
done

docker network create "$net" >/dev/null
d() { docker run -d --label "graflogin=$run" --network "$net" "$@" >/dev/null; }

# --- a test CA, and a certificate from it for both hosts
mkdir -p "$tmp/certs" "$tmp/dyn" "$tmp/ca"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=graflogin test CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "subjectKeyIdentifier=hash" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout "$tmp/certs/ca.key" -out "$tmp/ca/ca.pem" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=$auth_host" -keyout "$tmp/certs/leaf.key" -out "$tmp/certs/leaf.csr" 2>/dev/null
printf 'subjectAltName=DNS:%s,DNS:%s\nbasicConstraints=CA:FALSE\nauthorityKeyIdentifier=keyid\n' "$auth_host" "$graf_host" >"$tmp/certs/leaf.ext"
openssl x509 -req -in "$tmp/certs/leaf.csr" -CA "$tmp/ca/ca.pem" -CAkey "$tmp/certs/ca.key" -CAcreateserial -days 2 \
  -extfile "$tmp/certs/leaf.ext" -out "$tmp/certs/leaf.crt" 2>/dev/null

# --- Postgres, with a non-superuser owner as in prod
d --name "$run-pg" --network-alias postgres -e POSTGRES_PASSWORD=superpw "$pg_img"
for _ in $(seq 1 60); do
  docker exec "$run-pg" psql -h 127.0.0.1 -U postgres -c "CREATE ROLE authentik LOGIN PASSWORD 'testpw'" \
    -c "CREATE DATABASE authentik OWNER authentik" >/dev/null 2>&1 && break
  sleep 2
done
docker exec -e PGPASSWORD=testpw "$run-pg" psql -h 127.0.0.1 -U authentik -d authentik -At -c 'select 1' >/dev/null || fail "postgres did not start"

# --- exactly these blueprints: flows, login-session, grafana, and the Ops group with only its Grafana binding
mkdir -p "$tmp/blueprints"
cm_data() { yq '.data | to_entries | .[0].value' "$1" | subst; }
for n in flows login-session grafana; do cm_data "apps/prod/authentik/blueprints/$n/$n.blueprint.yaml" >"$tmp/blueprints/$n.yaml"; done
yq '.data | to_entries | .[0].value' apps/prod/authentik/blueprints/groups/ops-group.blueprint.yaml | subst |
  yq '.entries |= [.[] | select(.id == "ops-group" or .identifiers.target[1][1] == "grafana")]' >"$tmp/blueprints/ops-group.yaml"
[ "$(yq '.entries | length' "$tmp/blueprints/ops-group.yaml")" = 2 ] || fail "the Ops extract should keep the group and its Grafana binding only"

# --- Traefik with the test certificate in front of both
cat >"$tmp/dyn/routes.yml" <<EOF
tls:
  certificates:
    - certFile: /certs/leaf.crt
      keyFile: /certs/leaf.key
http:
  routers:
    authentik:
      rule: Host(\`$auth_host\`)
      service: authentik
      tls: {}
    grafana:
      rule: Host(\`$graf_host\`)
      service: grafana
      tls: {}
  services:
    authentik:
      loadBalancer:
        servers:
          - url: http://authentik-server:9000
    grafana:
      loadBalancer:
        servers:
          - url: http://grafana:3000
EOF
chmod -R a+rX "$tmp"

ak_env=(
  -e "AUTHENTIK_SECRET_KEY=$(openssl rand -hex 32)"
  -e AUTHENTIK_POSTGRESQL__HOST=postgres -e AUTHENTIK_POSTGRESQL__USER=authentik
  -e AUTHENTIK_POSTGRESQL__NAME=authentik -e AUTHENTIK_POSTGRESQL__PASSWORD=testpw
  -e AUTHENTIK_ERROR_REPORTING__ENABLED=false -e AUTHENTIK_DISABLE_UPDATE_CHECK=true
  -e AUTHENTIK_DISABLE_STARTUP_ANALYTICS=true -e "GRAFANA_CLIENT_SECRET=$client_secret"
  -v "$tmp/blueprints:/blueprints/custom:ro" -v "$tmp/ca:/ca:ro"
)
d --name "$run-server" --network-alias authentik-server "${ak_env[@]}" "$ak_img" server
d --name "$run-worker" "${ak_env[@]}" "$ak_img" worker
d --name "$run-traefik" --network-alias "$auth_host" --network-alias "$graf_host" \
  -v "$tmp/dyn:/dyn:ro" -v "$tmp/certs:/certs:ro" \
  "$traefik_img" --entrypoints.websecure.address=:443 --providers.file.directory=/dyn --providers.file.watch=true
d --name "$run-grafana" --network-alias grafana --tmpfs /tmp --tmpfs /var/lib/grafana:uid=472 --tmpfs /var/lib/grafana-search:uid=472 \
  --tmpfs /var/log/grafana:uid=472 -v "$tmp/grafana.ini:/etc/grafana/grafana.ini:ro" -v "$tmp/ca:/ca:ro" \
  "${graf_env[@]}" "$graf_img"

cat >"$tmp/driver.py" <<'PY'
import base64
import hashlib
import json
import os
import struct
import sys
import time
from urllib.parse import urljoin, urlparse

sys.path.insert(0, "/authentik")
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")

import cbor2
import django
import httpx
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

django.setup()

from authentik.blueprints.models import BlueprintInstance
from authentik.blueprints.v1.tasks import apply_blueprint
from authentik.core.models import Group, User
from authentik.providers.oauth2.models import OAuth2Provider
from authentik.stages.authenticator_webauthn.models import WebAuthnDevice
from authentik.tenants.models import Tenant

AUTH = os.environ["AUTH_HOST"]
GRAF = os.environ["GRAFANA_HOST"]
CA = "/ca/ca.pem"
ORIGIN = f"https://{AUTH}"
PASSWORD = "Pw-" + os.urandom(12).hex()
OURS = ["clean-slug-flows", "login-session-remember-me", "grafana-oauth", "ops-access-group"]
failures = []


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


class Passkey:
    """Software authenticator: ES256 credential that signs WebAuthn assertions."""

    def __init__(self):
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.cred_id = os.urandom(32)
        self.counter = 0

    def cose_public_key(self) -> bytes:
        nums = self.key.public_key().public_numbers()
        return cbor2.dumps(
            {1: 2, 3: -7, -1: 1, -2: nums.x.to_bytes(32, "big"), -3: nums.y.to_bytes(32, "big")}
        )

    def assertion(self, options: dict) -> dict:
        client_data = json.dumps(
            {"type": "webauthn.get", "challenge": options["challenge"], "origin": ORIGIN, "crossOrigin": False}
        ).encode()
        self.counter += 1
        auth_data = (
            hashlib.sha256(options["rpId"].encode()).digest() + bytes([0x05]) + struct.pack(">I", self.counter)
        )
        signature = self.key.sign(auth_data + hashlib.sha256(client_data).digest(), ec.ECDSA(hashes.SHA256()))
        return {
            "id": b64u(self.cred_id),
            "rawId": b64u(self.cred_id),
            "type": "public-key",
            "response": {
                "clientDataJSON": b64u(client_data),
                "authenticatorData": b64u(auth_data),
                "signature": b64u(signature),
            },
            "clientExtensionResults": {},
        }


def wait_for(condition, what, seconds=300):
    deadline = time.time() + seconds
    last = ""
    while time.time() < deadline:
        try:
            if condition():
                return
        except Exception as exc:
            last = repr(exc)[:200]
        time.sleep(3)
    raise SystemExit(f"FAIL: timed out waiting for {what} {last}")


def blueprints_applied():
    """Our blueprints need upstream's default flow, so re-send one that lost the race, as an admin would."""
    statuses = dict(BlueprintInstance.objects.filter(name__in=OURS).values_list("name", "status"))
    if len(statuses) == len(OURS) and set(statuses.values()) == {"successful"}:
        return True
    if BlueprintInstance.objects.filter(name="Default - Authentication flow", status="successful").exists():
        for instance in BlueprintInstance.objects.filter(name__in=OURS, status="error"):
            apply_blueprint.send_with_options(args=(instance.pk,), rel_obj=instance)
    return False


def make_user(username, groups=(), passkey=False):
    user = User.objects.create(username=username, name=username, email=f"{username}@{AUTH.split('.', 1)[1]}")
    user.set_password(PASSWORD)
    user.save()
    for group in groups:
        group.users.add(user)
    key = None
    if passkey:
        key = Passkey()
        WebAuthnDevice.objects.create(
            user=user, name="passkey", confirmed=True, credential_id=b64u(key.cred_id),
            public_key=b64u(key.cose_public_key()), sign_count=0, rp_id=AUTH,
        )
    return user, key


class Browse:
    """Follows redirects by hand, driving Authentik's flow pages through the executor API as the browser does."""

    def __init__(self, username, passkey=None):
        self.client = httpx.Client(verify=CA, timeout=60, follow_redirects=False)
        self.username = username
        self.passkey = passkey
        self.trace = []
        self.callback_with_code = False
        self.refused = ""
        self.page = ""

    @staticmethod
    def json(resp):
        try:
            return resp.json()
        except ValueError:
            return {"component": f"non-JSON {resp.status_code} {resp.headers.get('location', '')[:80]} {resp.text[:80]!r}"}

    def flow(self, url):
        parsed = urlparse(url)
        slug = parsed.path.rstrip("/").rsplit("/", 1)[-1]
        path = f"https://{AUTH}/api/v3/flows/executor/{slug}/"
        params = {"query": parsed.query}
        challenge = self.json(self.client.get(path, params=params, follow_redirects=True))
        for _ in range(12):
            component = challenge.get("component")
            self.trace.append(component)
            if challenge.get("response_errors"):
                self.refused = json.dumps(challenge["response_errors"])[:200]
                return None
            if component == "xak-flow-redirect":
                return urljoin(url, challenge["to"])
            if component == "ak-stage-identification":
                body = {"uid_field": self.username, "password": PASSWORD}
            elif component == "ak-stage-password":
                body = {"password": PASSWORD}
            elif component == "ak-stage-authenticator-validate":
                kinds = {c["device_class"]: c for c in challenge["device_challenges"]}
                if self.passkey is None or "webauthn" not in kinds:
                    self.refused = f"no usable device in {sorted(kinds)}"
                    return None
                options = kinds["webauthn"]["challenge"]
                assert options["userVerification"] == "required", options
                body = {"webauthn": self.passkey.assertion(options)}
            elif component == "ak-stage-user-login":
                body = {"remember_me": True}
            elif component == "ak-stage-consent":
                body = {}
            else:
                self.refused = challenge.get("error_message") or component or json.dumps(challenge)[:200]
                return None
            challenge = self.json(self.client.post(path, params=params, json={"component": component, **body}, follow_redirects=True))
        self.refused = "the flow did not finish in 12 steps"
        return None

    def sign_in_to_grafana(self):
        url = f"https://{GRAF}/"
        for _ in range(30):
            parsed = urlparse(url)
            if parsed.netloc == GRAF and parsed.path == "/login/generic_oauth" and "code=" in parsed.query:
                self.callback_with_code = True
            if parsed.netloc == AUTH and parsed.path.startswith("/if/flow/"):
                url = self.flow(url)
                if url is None:
                    return
                continue
            resp = self.client.get(url)
            if resp.is_redirect:
                url = urljoin(url, resp.headers["location"])
                continue
            self.trace.append(f"{resp.status_code} {parsed.netloc}{parsed.path}")
            self.page = resp.text
            if parsed.netloc == AUTH and not self.refused:
                self.refused = f"Authentik answered {resp.status_code} at {parsed.path}"
            return
        self.refused = "too many redirects"

    def grafana(self, path):
        return self.client.get(f"https://{GRAF}{path}")

    def __str__(self):
        return f"{' > '.join(self.trace)} ({self.refused or 'no refusal'})"


def case(name, problem):
    if problem:
        failures.append(name)
        print(f"FAIL: {name}: {problem}", flush=True)
    else:
        print(f"PASS: {name}", flush=True)


def wait_grafana():
    return httpx.get(f"https://{GRAF}/api/health", verify=CA, timeout=10).status_code == 200


def main():
    ops = Group.objects.get(name="Ops")
    plain = Group.objects.create(name="test-users")
    ops_user, ops_key = make_user("ops-passkey", [ops], passkey=True)
    ops_nokey, _ = make_user("ops-nopasskey", [ops])
    outsider, _ = make_user("outsider", [plain])

    # A fresh database leaves the provider's grant types empty; prod's were filled by an upgrade.
    provider = OAuth2Provider.objects.get(client_id="grafana")
    if not provider.grant_types:
        provider.grant_types = ["authorization_code", "refresh_token"]
        provider.save()
        print("INFO: set the provider's grant types, which a fresh database leaves empty", flush=True)

    b = Browse(ops_user.username, ops_key)
    b.sign_in_to_grafana()
    print(f"INFO: ops with a passkey: {b}", flush=True)
    me = b.grafana("/api/user")
    problem = None
    if me.status_code != 200:
        problem = f"/api/user answered {me.status_code}"
    else:
        orgs = b.grafana("/api/user/orgs").json()
        roles = [o["role"] for o in orgs]
        if roles != ["Admin"]:
            problem = f"organisation roles {roles}, want ['Admin']"
        elif not b.callback_with_code:
            problem = "the sign-in never came back to Grafana with a code"
    case("ops-user-with-passkey-gets-admin", problem)

    b = Browse(outsider.username)
    b.sign_in_to_grafana()
    print(f"INFO: outside Ops: {b}", flush=True)
    problem = None
    if b.callback_with_code:
        problem = f"Authentik sent the user back to Grafana with a code ({b})"
    elif "ak-stage-user-login" not in b.trace:
        problem = f"the user never signed in to Authentik, so the refusal says nothing about Grafana ({b})"
    elif "Permission denied" not in b.page:
        problem = f"the authorize step did not answer with Authentik's permission denied page ({b})"
    elif b.grafana("/api/user").status_code == 200:
        problem = "Grafana gave the user a session"
    case("user-outside-ops-refused-at-authorize", problem)

    b = Browse(ops_nokey.username)
    b.sign_in_to_grafana()
    print(f"INFO: Ops without a passkey: {b}", flush=True)
    problem = None
    if b.callback_with_code:
        problem = f"Authentik sent the user back to Grafana with a code ({b})"
    elif "ak-stage-access-denied" not in b.trace or "authenticator" not in b.refused:
        problem = f"the passkey stage did not deny the user ({b})"
    elif b.grafana("/api/user").status_code == 200:
        problem = "Grafana gave the user a session"
    case("ops-user-without-passkey-denied", problem)
    return 1 if failures else 0


if __name__ == "__main__":
    with Tenant.objects.get(schema_name="public"):
        wait_for(blueprints_applied, "the four blueprints to report successful", seconds=600)
        print("INFO: all four blueprints report successful", flush=True)
        wait_for(wait_grafana, "Grafana to answer through Traefik", seconds=300)
        sys.exit(main())
PY

info "waiting for Authentik and Grafana"
set +e
for _ in $(seq 1 120); do
  docker exec "$run-worker" python -c '
import sys, urllib.request
sys.exit(0 if urllib.request.urlopen("http://authentik-server:9000/-/health/ready/", timeout=5).status < 300 else 1)' >/dev/null 2>&1 && break
  sleep 3
done
docker exec -i -e "AUTH_HOST=$auth_host" -e "GRAFANA_HOST=$graf_host" "$run-worker" python - <"$tmp/driver.py" >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
grep -E '^(INFO|PASS|FAIL):' "$tmp/out" || true
if [ "$rc" -ne 0 ]; then
  grep -v '^{' "$tmp/err" | tail -30 >&2 || true
  fail "test driver exited $rc"
fi
for c in ops-user-with-passkey-gets-admin user-outside-ops-refused-at-authorize ops-user-without-passkey-denied; do
  grep -qx "PASS: $c" "$tmp/out" || fail "no PASS line for $c"
done
echo PASS
