#!/usr/bin/env bash

# Signs in to the pinned Authentik with a software passkey and uses the tokens against k3s, with the real blueprint, RBAC and node file.
# usage: scripts/test-kubectl-auth.sh   (needs docker, yq, kustomize, openssl; KEEP_STACK=1 leaves the containers up)

set -Eeuo pipefail

# Recorded silently; cleanup prints it only if the script dies without fail() having said why.
last_err=
trap 'last_err="exit $? at line $LINENO: $BASH_COMMAND"' ERR

cd "$(git rev-parse --show-toplevel)"

# Same version as the cluster (README, "Upgrading k3s").
k3s_image=rancher/k3s:v1.35.9-k3s1
proxy_image=nginx:1.29-alpine
host=authentik.test

run_id="ktl-$$"
tmp=$(mktemp -d)
net="$run_id-net"
db="$run_id-db"
ak="$run_id-ak"
proxy="$run_id-proxy"
k3s="$run_id-k3s"

cleanup() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ -z "${failed_cleanly:-}" ]; then
    echo "FAIL: unexpected exit $rc (${last_err:-no failing command recorded})" >&2
  fi
  if [ "${KEEP_STACK:-}" = 1 ]; then
    echo "INFO: kept $run_id (docker rm -fv $ak $db $proxy $k3s; docker network rm $net)" >&2
    return
  fi
  docker rm -fv "$ak" "$db" "$proxy" "$k3s" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; failed_cleanly=1; exit 1; }

# Printed by the driver, which runs while the stack is healthy.
cases=(
  anonymous-denied
  forged-token-denied
  view-reads-nodes-and-crds
  view-cannot-read-secrets
  view-cannot-write-exec-or-proxy-nodes
  view-token-of-admin-member-is-not-admin
  view-refresh-works
  view-refresh-after-group-removal-denied
  view-refresh-after-deactivation-denied
  view-non-member-denied
  admin-is-cluster-admin
  admin-prompts-passkey-every-time
  admin-without-passkey-denied
  admin-non-member-denied
  admin-gets-no-refresh-token
  other-app-token-denied
  unlisted-redirect-denied
  token-lifetime-limit-enforced
)
# Printed below, because they stop and restart the stack.
late_cases=(
  cached-keys-survive-authentik-outage
  k3s-starts-with-authentik-down
  empty-jwt-reload-disables-sign-in
)

hr=apps/prod/authentik/authentik.hr.yaml
ak_tag=$(yq '.spec.values.global.image.tag // ""' "$hr")
[ -n "$ak_tag" ] || ak_tag=$(yq '.spec.chart.spec.version' apps/base/authentik/authentik.hr.yaml)
case "$ak_tag" in "" | null) fail "could not derive the Authentik version from apps/base/authentik/authentik.hr.yaml" ;; esac
ak_image=ghcr.io/goauthentik/server:$ak_tag
pg_image=$(yq -r '.spec.values.cluster.imageName' apps/base/authentik/postgres.hr.yaml)
echo "INFO: authentik $ak_image"
echo "INFO: postgres $pg_image"
echo "INFO: k3s $k3s_image"

readme=infrastructure/kubectl-auth/README.md
node_file=infrastructure/kubectl-auth/node/authentication-config.yaml
grep -qF 'authentication-config=/etc/rancher/k3s/authentication-config.yaml' "$readme" ||
  fail "$readme no longer installs the drop-in this test uses"

# Extract the real ConfigMap payloads exactly as the chart mounts them.
mkdir -p "$tmp/blueprints"
for name in flows kubectl; do
  src=apps/prod/authentik/blueprints/$name/$name.blueprint.yaml
  key=$(yq -r '.data | to_entries | .[0] | .key' "$src")
  yq -r '.data | to_entries | .[0] | .value' "$src" >"$tmp/blueprints/$key"
done
# A second application with the everyday scope mapping, to show a trusted-looking token from another issuer is refused.
cat >"$tmp/blueprints/other-app.yaml" <<'EOF'
version: 1
metadata:
  name: test-other-app
entries:
  - model: authentik_providers_oauth2.oauth2provider
    id: other-provider
    identifiers:
      client_id: other
    attrs:
      name: Other OAuth Provider
      authorization_flow: !Find [authentik_flows.flow, [slug, provider-authorization]]
      invalidation_flow: !Find [authentik_flows.flow, [slug, provider-invalidation]]
      client_type: public
      grant_types: [authorization_code]
      client_id: other
      include_claims_in_id_token: true
      redirect_uris:
        - matching_mode: strict
          url: http://127.0.0.1:18002/
      signing_key: !Find [authentik_crypto.certificatekeypair, [name, "authentik Self-signed Certificate"]]
      property_mappings:
        - !Find [authentik_providers_oauth2.scopemapping, [scope_name, "openid"]]
        - !Find [authentik_providers_oauth2.scopemapping, [name, kubectl-groups]]
  - model: authentik_core.application
    identifiers:
      slug: other
    attrs:
      name: Other
      slug: other
      provider: !KeyOf other-provider
EOF
chmod 755 "$tmp" "$tmp/blueprints"
chmod 644 "$tmp"/blueprints/*
ls "$tmp/blueprints" | sed 's/^/INFO: blueprint /'

# Test CA and a server certificate for the issuer host; the node file gets this CA in place of the system roots.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/ca.key" -out "$tmp/ca.pem" -days 2 -subj "/CN=test-ca" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" -addext "subjectKeyIdentifier=hash" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout "$tmp/server.key" -out "$tmp/server.csr" -subj "/CN=$host" >/dev/null 2>&1
printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nauthorityKeyIdentifier=keyid:always\nsubjectKeyIdentifier=hash\n' "$host" >"$tmp/server.ext"
openssl x509 -req -in "$tmp/server.csr" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" -CAcreateserial \
  -out "$tmp/server.pem" -days 2 -extfile "$tmp/server.ext" >/dev/null 2>&1
chmod 644 "$tmp"/*.pem "$tmp"/server.key

cat >"$tmp/nginx.conf" <<EOF
server {
  listen 443 ssl;
  server_name $host;
  ssl_certificate /certs/server.pem;
  ssl_certificate_key /certs/server.key;
  location / {
    proxy_pass http://$ak:9000;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For \$remote_addr;
  }
}
EOF

# The node file as the README installs it: placeholder replaced with sed, then the test CA added.
sed "s/OAUTH_HOST/$host/" "$node_file" >"$tmp/authentication-config.yaml"
CA_FILE="$tmp/ca.pem" yq -i '(.jwt[].issuer.certificateAuthority) = load_str(strenv(CA_FILE))' "$tmp/authentication-config.yaml"
printf 'kube-apiserver-arg+:\n  - authentication-config=/etc/rancher/k3s/authentication-config.yaml\n' >"$tmp/60-authentication.yaml"
printf 'disable: [traefik, servicelb, metrics-server, coredns, local-storage]\n' >"$tmp/10-test.yaml"

cat >"$tmp/driver.py" <<'PY'
import base64
import hashlib
import hmac
import json
import os
import struct
import sys
import time
import traceback
from urllib.parse import parse_qs, urlparse

sys.path.insert(0, "/authentik")
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")

import cbor2
import django
import httpx
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa

django.setup()

from authentik.blueprints.models import BlueprintInstance
from authentik.blueprints.v1.tasks import apply_blueprint
from authentik.core.models import Group, User
from authentik.providers.oauth2.models import OAuth2Provider
from authentik.stages.authenticator_totp.models import TOTPDevice
from authentik.stages.authenticator_webauthn.models import WebAuthnDevice
from authentik.tenants.models import Tenant

HOST = "authentik.test"
BASE = f"https://{HOST}"
CA = "/tmp/ca.pem"
K8S = "https://k3s:6443"
PASSWORD = "Pw-" + os.urandom(12).hex()
ISSUER = {"kubectl": f"{BASE}/application/o/kubectl/", "kubectl-admin": f"{BASE}/application/o/kubectl-admin/"}
REDIRECT = {"kubectl": "http://127.0.0.1:18000/", "kubectl-admin": "http://127.0.0.1:18001/", "other": "http://127.0.0.1:18002/"}
failures = []


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def b64u_decode(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def claims_of(jwt: str) -> dict:
    return json.loads(b64u_decode(jwt.split(".")[1]))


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

    def assertion(self, options: dict, user_verified: bool = True) -> dict:
        client_data = json.dumps(
            {"type": "webauthn.get", "challenge": options["challenge"], "origin": BASE, "crossOrigin": False}
        ).encode()
        self.counter += 1
        flags = 0x01 | (0x04 if user_verified else 0)
        auth_data = hashlib.sha256(options["rpId"].encode()).digest() + bytes([flags]) + struct.pack(">I", self.counter)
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


def totp_code(device) -> str:
    counter = int(time.time() // device.step)
    digest = hmac.new(bytes.fromhex(device.key), struct.pack(">Q", counter), "sha1").digest()
    offset = digest[-1] & 15
    number = struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF
    return str(number % 10**device.digits).zfill(device.digits)


def new_client():
    # Django's CSRF check on HTTPS wants a Referer, which a browser always sends.
    return httpx.Client(
        base_url=BASE, verify=CA, timeout=60, follow_redirects=False, headers={"Referer": BASE + "/"}
    )


def drive_flow(client, slug, query, passkey=None, totp=None, username=None, uv=True):
    """Walk a flow executor like the browser. Returns (redirect target or None, component trace, detail)."""
    path = f"/api/v3/flows/executor/{slug}/"
    params = {"query": query} if query else {}
    # A flow with nothing left to ask redirects to its own API URL for the final challenge.
    challenge = client.get(path, params=params, follow_redirects=True).json()
    trace = []
    for _ in range(10):
        component = challenge.get("component")
        trace.append(component)
        if challenge.get("response_errors"):
            return None, trace, json.dumps(challenge["response_errors"])
        if component == "xak-flow-redirect":
            return challenge["to"], trace, ""
        if component == "ak-stage-identification":
            body = {"uid_field": username, "password": PASSWORD}
        elif component == "ak-stage-password":
            body = {"password": PASSWORD}
        elif component == "ak-stage-authenticator-validate":
            kinds = {c["device_class"]: c for c in challenge["device_challenges"]}
            if passkey is not None and "webauthn" in kinds:
                body = {"webauthn": passkey.assertion(kinds["webauthn"]["challenge"], uv)}
            elif totp is not None and "totp" in kinds:
                body = {"code": totp_code(totp)}
            else:
                return None, trace, f"prompted for a device, none offered ({sorted(kinds)})"
        elif component == "ak-stage-user-login":
            body = {"remember_me": False}
        else:
            return None, trace, challenge.get("error_message") or component
        challenge = client.post(
            path,
            params=params,
            json={"component": component, **body},
            headers={"X-authentik-CSRF": client.cookies.get("authentik_csrf", "")},
            follow_redirects=True,
        ).json()
    return None, trace, "flow did not finish"


def sign_in(user, passkey=None, totp=None):
    client = new_client()
    target, trace, detail = drive_flow(
        client, "authentication-flow", "", passkey=passkey, totp=totp, username=user.username
    )
    me = client.get("/api/v3/core/users/me/")
    if me.status_code != 200 or me.json()["user"]["username"] != user.username:
        raise RuntimeError(f"sign-in as {user.username} failed: {trace} {detail}")
    return client


def authorize(client, app, passkey=None, redirect=None, scope=None, uv=True):
    """Returns (code, verifier, trace). The code is None when authentik did not issue one."""
    redirect = redirect or REDIRECT[app]
    verifier = b64u(os.urandom(32))
    params = {
        "client_id": app,
        "redirect_uri": redirect,
        "response_type": "code",
        "scope": scope or f"openid {app}",
        "state": "s",
        "code_challenge": b64u(hashlib.sha256(verifier.encode()).digest()),
        "code_challenge_method": "S256",
    }
    response = client.get("/application/o/authorize/", params=params)
    trace = []
    for _ in range(6):
        if response.status_code not in (301, 302, 303, 307):
            return None, verifier, trace + [f"http {response.status_code}"]
        location = response.headers["location"]
        if location.startswith(redirect):
            query = parse_qs(urlparse(location).query)
            return (query.get("code") or [None])[0], verifier, trace + ["redirect"]
        parsed = urlparse(location)
        if parsed.path.startswith("/if/flow/"):
            slug = parsed.path.split("/")[3]
            target, flow_trace, detail = drive_flow(client, slug, parsed.query, passkey=passkey, uv=uv)
            trace += flow_trace
            if target is None:
                return None, verifier, trace + [detail]
            query = parse_qs(urlparse(target).query)
            return (query.get("code") or [None])[0], verifier, trace
        response = client.get(location)
    return None, verifier, trace + ["too many redirects"]


def exchange(client, app, code, verifier):
    return client.post(
        "/application/o/token/",
        data={
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": REDIRECT[app],
            "client_id": app,
            "code_verifier": verifier,
        },
    )


def tokens(client, app, passkey=None, scope=None):
    """Full authorization-code exchange. Returns the token response, or None when no code was issued."""
    code, verifier, trace = authorize(client, app, passkey=passkey, scope=scope)
    if not code:
        print(f"INFO: {app}: no code ({' > '.join(trace)})", flush=True)
        return None
    response = exchange(client, app, code, verifier)
    if response.status_code != 200:
        print(f"INFO: {app}: token endpoint {response.status_code}", flush=True)
        return None
    return response.json()


def refresh(client, app, refresh_token):
    return client.post(
        "/application/o/token/",
        data={"grant_type": "refresh_token", "refresh_token": refresh_token, "client_id": app},
    )


def k8s(token, method, path, body=None):
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    response = httpx.request(method, K8S + path, headers=headers, json=body, verify=False, timeout=30)
    try:
        data = response.json()
    except ValueError:
        data = {}
    return response.status_code, data


def can_i(token, verb, group="", resource="*", subresource="", namespace=""):
    attrs = {"verb": verb, "group": group, "resource": resource}
    if subresource:
        attrs["subresource"] = subresource
    if namespace:
        attrs["namespace"] = namespace
    status, data = k8s(
        token,
        "POST",
        "/apis/authorization.k8s.io/v1/selfsubjectaccessreviews",
        {"apiVersion": "authorization.k8s.io/v1", "kind": "SelfSubjectAccessReview", "spec": {"resourceAttributes": attrs}},
    )
    if status not in (200, 201):
        raise RuntimeError(f"access review answered {status}")
    return data["status"]["allowed"]


def whoami(token):
    status, data = k8s(
        token,
        "POST",
        "/apis/authentication.k8s.io/v1/selfsubjectreviews",
        {"apiVersion": "authentication.k8s.io/v1", "kind": "SelfSubjectReview"},
    )
    if status not in (200, 201):
        raise RuntimeError(f"self subject review answered {status}")
    return data["status"]["userInfo"]


def id_token(token_response):
    return token_response["id_token"]


def refused(token_response):
    """True when no usable token came out, or k3s answers 401 to the one that did."""
    if token_response is None:
        return True
    return k8s(id_token(token_response), "GET", "/api/v1/nodes")[0] == 401


_users = {}


def make_user(name, groups=(), passkey=False, totp=False):
    User.objects.filter(username=name).delete()
    user = User.objects.create(username=name, name=name, email=f"{name}@example.test")
    user.set_password(PASSWORD)
    user.save()
    for group in groups:
        group.users.add(user)
    key = None
    device = None
    if passkey:
        key = Passkey()
        WebAuthnDevice.objects.create(
            user=user,
            name="passkey",
            confirmed=True,
            credential_id=b64u(key.cred_id),
            public_key=b64u(key.cose_public_key()),
            sign_count=0,
            rp_id=HOST,
        )
    if totp:
        device = TOTPDevice.objects.create(user=user, name="totp", confirmed=True)
    _users[name] = (user, key, device)
    return _users[name]


def check(name, fn):
    """fn returns None when the behaviour holds, or a message when it doesn't."""
    try:
        problem = fn()
    except Exception as exc:  # a broken client must fail the case, not end the run
        traceback.print_exc(file=sys.stderr)
        problem = f"error: {exc!r}"[:400]
    if problem:
        failures.append(name)
        print(f"FAIL: {name}: {problem}", flush=True)
    else:
        print(f"PASS: {name}", flush=True)


def wait_for(condition, what, seconds=300):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if condition():
            return
        time.sleep(3)
    raise SystemExit(f"FAIL: timed out waiting for {what}")


OURS = ["clean-slug-flows", "kubectl-oidc", "test-other-app"]


def blueprints_applied():
    """Our blueprints need upstream's defaults, so re-send one that lost the race, as an admin would."""
    statuses = dict(BlueprintInstance.objects.filter(name__in=OURS).values_list("name", "status"))
    if len(statuses) == len(OURS) and set(statuses.values()) == {"successful"}:
        return True
    upstream = BlueprintInstance.objects.filter(name="Default - Authentication flow", status="successful").exists()
    if upstream:
        for instance in BlueprintInstance.objects.filter(name__in=OURS, status="error"):
            apply_blueprint.send_with_options(args=(instance.pk,), rel_obj=instance)
    return False


def setup_users():
    ops = Group.objects.get(name="Ops")
    admins = Group.objects.get(name="kubectl-admins")
    Group.objects.filter(name="test-superusers").delete()
    su_group = Group.objects.create(name="test-superusers", is_superuser=True)
    return {
        "viewer": make_user("viewer", [ops], passkey=True),
        "viewer-refresh": make_user("viewer-refresh", [ops], passkey=True),
        "viewer-group": make_user("viewer-group", [ops], passkey=True),
        "viewer-deact": make_user("viewer-deact", [ops], passkey=True),
        "viewer-long": make_user("viewer-long", [ops], passkey=True),
        "viewer-pk": make_user("viewer-pk", [ops], passkey=True),
        "dual": make_user("dual", [ops, admins], passkey=True),
        "admin": make_user("admin", [admins], passkey=True),
        "admin-nopk": make_user("admin-nopk", [admins], totp=True),
        "plain": make_user("plain", []),
        "superuser": make_user("superuser", [su_group], passkey=True),
        "mint": make_user("mint", [ops], passkey=True),
    }


def warm_up(user, key):
    """k3s retries an issuer that was unreachable at its start, so wait until it trusts ours before testing."""
    token = id_token(tokens(sign_in(user, passkey=key), "kubectl", scope="openid kubectl"))
    wait_for(lambda: k8s(token, "GET", "/api/v1/nodes")[0] == 200, "k3s to reach the issuer", seconds=240)


def main():
    u = setup_users()
    warm_up(*u["mint"][:2])

    def login(name):
        user, key, device = u[name]
        return sign_in(user, passkey=key, totp=device)

    def viewer_tokens(name, scope="openid kubectl offline_access"):
        return tokens(login(name), "kubectl", scope=scope)

    # --- anonymous and forged -------------------------------------------------
    def anonymous():
        bad = {}
        for path in ("/version", "/api/v1/nodes", "/api/v1/namespaces/kube-system/secrets"):
            status = k8s(None, "GET", path)[0]
            if status != 401:
                bad[path] = status
        if k8s("not-a-jwt", "GET", "/api/v1/nodes")[0] != 401:
            bad["garbage-token"] = "not 401"
        return f"anonymous answered {bad}" if bad else None

    check("anonymous-denied", anonymous)

    def forged():
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        now = int(time.time())
        out = {}
        for app, group in (("kubectl", "Ops"), ("kubectl-admin", "kubectl-admins")):
            header = b64u(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
            payload = b64u(
                json.dumps(
                    {"iss": ISSUER[app], "aud": app, "sub": "x", "iat": now, "exp": now + 300,
                     "preferred_username": "mallory", "groups": [group]}
                ).encode()
            )
            sig = key.sign(f"{header}.{payload}".encode(), padding.PKCS1v15(), hashes.SHA256())
            token = f"{header}.{payload}.{b64u(sig)}"
            status = k8s(token, "GET", "/api/v1/nodes")[0]
            if status != 401:
                out[app] = status
        return f"forged token answered {out}" if out else None

    check("forged-token-denied", forged)

    # --- everyday app ---------------------------------------------------------
    def reads():
        tr = viewer_tokens("viewer")
        if tr is None:
            return "viewer got no token"
        token = id_token(tr)
        claims = claims_of(token)
        if claims["iss"] != ISSUER["kubectl"] or claims["aud"] != "kubectl" or claims["groups"] != ["Ops"]:
            return f"unexpected claims iss={claims['iss']} aud={claims['aud']} groups={claims['groups']}"
        if claims["exp"] - claims["iat"] > 660:
            return f"token lives {claims['exp'] - claims['iat']}s"
        info = whoami(token)
        if info["username"] != "authentik-view:viewer":
            return f"username is {info['username']}"
        bad = [g for g in info["groups"] if not g.startswith("authentik-view:") and g != "system:authenticated"]
        if bad or "authentik-view:Ops" not in info["groups"]:
            return f"groups are {info['groups']}"
        for path in (
            "/api/v1/nodes",
            "/api/v1/persistentvolumes",
            "/apis/storage.k8s.io/v1/storageclasses",
            "/apis/k3s.cattle.io/v1/addons",
            "/api/v1/namespaces/kube-system/pods",
        ):
            status, data = k8s(token, "GET", path)
            if status != 200:
                return f"GET {path} answered {status}"
            if path in ("/api/v1/nodes", "/apis/k3s.cattle.io/v1/addons") and not data.get("items"):
                return f"GET {path} returned no items"
        return None

    check("view-reads-nodes-and-crds", reads)

    def no_secrets():
        token = id_token(viewer_tokens("viewer"))
        bad = {}
        for path in ("/api/v1/secrets", "/api/v1/namespaces/kube-system/secrets", "/api/v1/namespaces/kube-system/secrets/k3s-serving"):
            status = k8s(token, "GET", path)[0]
            if status != 403:
                bad[path] = status
        for verb in ("get", "list", "watch"):
            if can_i(token, verb, resource="secrets"):
                bad[f"can-i {verb} secrets"] = True
        return f"secrets reachable: {bad}" if bad else None

    check("view-cannot-read-secrets", no_secrets)

    def no_writes():
        token = id_token(viewer_tokens("viewer"))
        node = k8s(token, "GET", "/api/v1/nodes")[1]["items"][0]["metadata"]["name"]
        bad = {}
        denied = [
            ("create", "", "configmaps", ""),
            ("update", "", "configmaps", ""),
            ("patch", "", "configmaps", ""),
            ("delete", "", "configmaps", ""),
            ("create", "", "pods", "exec"),
            ("get", "", "pods", "exec"),
            ("create", "", "pods", "attach"),
            ("create", "", "pods", "portforward"),
            ("get", "", "nodes", "proxy"),
            ("create", "", "nodes", "proxy"),
            ("create", "", "pods", "proxy"),
            ("create", "", "serviceaccounts", "token"),
            ("create", "rbac.authorization.k8s.io", "clusterrolebindings", ""),
            ("create", "k3s.cattle.io", "addons", ""),
            ("*", "*", "*", ""),
        ]
        for verb, group, resource, sub in denied:
            if can_i(token, verb, group, resource, sub):
                bad[f"{verb} {group}/{resource}/{sub}"] = "allowed"
        body = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "x"}}
        probes = [
            ("POST", "/api/v1/namespaces/default/configmaps", body),
            ("DELETE", "/api/v1/namespaces/default/configmaps/x", None),
            ("GET", f"/api/v1/nodes/{node}/proxy/healthz", None),
            ("POST", "/api/v1/namespaces/kube-system/pods/x/exec", None),
        ]
        for method, path, payload in probes:
            status = k8s(token, method, path, payload)[0]
            if status != 403:
                bad[f"{method} {path}"] = status
        return f"writes reachable: {bad}" if bad else None

    check("view-cannot-write-exec-or-proxy-nodes", no_writes)

    def dual_view():
        tr = tokens(login("dual"), "kubectl", scope="openid kubectl")
        if tr is None:
            return "dual user got no everyday token"
        token = id_token(tr)
        claims = claims_of(token)
        if claims["groups"] != ["Ops"]:
            return f"everyday token carries {claims['groups']}"
        if can_i(token, "*", "*", "*"):
            return "everyday token of an admin member is cluster-admin"
        if k8s(token, "GET", "/api/v1/secrets")[0] != 403:
            return "everyday token of an admin member reads secrets"
        if k8s(token, "GET", "/api/v1/nodes")[0] != 200:
            return "everyday token of an admin member cannot read nodes"
        return None

    check("view-token-of-admin-member-is-not-admin", dual_view)

    def refresh_works():
        client = login("viewer-refresh")
        tr = tokens(client, "kubectl", scope="openid kubectl offline_access")
        if tr is None or "refresh_token" not in tr:
            return "no refresh token issued"
        first = refresh(client, "kubectl", tr["refresh_token"])
        if first.status_code != 200:
            return f"refresh answered {first.status_code}: {first.text[:200]}"
        if k8s(first.json()["id_token"], "GET", "/api/v1/nodes")[0] != 200:
            return "refreshed token refused by k3s"
        second = refresh(client, "kubectl", tr["refresh_token"])
        if second.status_code != 200:
            return f"second refresh with the same token answered {second.status_code} (parallel agents would revoke each other)"
        return None

    check("view-refresh-works", refresh_works)

    def refresh_denied(name, mutate, what):
        client = login(name)
        tr = tokens(client, "kubectl", scope="openid kubectl offline_access")
        if tr is None or k8s(id_token(tr), "GET", "/api/v1/nodes")[0] != 200:
            return "no working token before the change"
        mutate(u[name][0])
        again = refresh(client, "kubectl", tr["refresh_token"])
        if again.status_code != 200:
            return None
        status = k8s(again.json()["id_token"], "GET", "/api/v1/nodes")[0]
        return None if status == 401 else f"refresh after {what} gave a token k3s answered {status}"

    check(
        "view-refresh-after-group-removal-denied",
        lambda: refresh_denied("viewer-group", lambda user: Group.objects.get(name="Ops").users.remove(user), "group removal"),
    )

    def deactivate(user):
        user.is_active = False
        user.save()

    check(
        "view-refresh-after-deactivation-denied",
        lambda: refresh_denied("viewer-deact", deactivate, "deactivation"),
    )

    def non_member():
        bad = []
        for name in ("plain", "superuser"):
            tr = tokens(login(name), "kubectl")
            if not refused(tr):
                bad.append(name)
        return f"{bad} got a working everyday token" if bad else None

    check("view-non-member-denied", non_member)

    # --- admin app ------------------------------------------------------------
    def admin_cluster_admin():
        key = u["admin"][1]
        tr = tokens(login("admin"), "kubectl-admin", passkey=key)
        if tr is None:
            return "admin got no token"
        token = id_token(tr)
        claims = claims_of(token)
        if claims["iss"] != ISSUER["kubectl-admin"] or claims["aud"] != "kubectl-admin" or claims["groups"] != ["kubectl-admins"]:
            return f"unexpected claims iss={claims['iss']} aud={claims['aud']} groups={claims['groups']}"
        if claims["exp"] - claims["iat"] > 960:
            return f"token lives {claims['exp'] - claims['iat']}s"
        info = whoami(token)
        if info["username"] != "authentik-admin:admin" or "authentik-admin:kubectl-admins" not in info["groups"]:
            return f"identity is {info['username']} {info['groups']}"
        if any(g.startswith("authentik-view:") for g in info["groups"]):
            return f"admin token carries everyday groups {info['groups']}"
        if not can_i(token, "*", "*", "*"):
            return "admin token is not cluster-admin"
        if k8s(token, "GET", "/api/v1/secrets")[0] != 200:
            return "admin cannot list secrets"
        return None

    check("admin-is-cluster-admin", admin_cluster_admin)

    def every_time():
        key = u["admin"][1]
        client = login("admin")
        before = key.counter
        code, _, trace = authorize(client, "kubectl-admin", passkey=key)
        if not code or "ak-stage-authenticator-validate" not in trace:
            return f"first approval: code={bool(code)} trace={trace}"
        code, _, trace = authorize(client, "kubectl-admin", passkey=None)
        if code or "ak-stage-authenticator-validate" not in trace:
            return f"second approval in the same session skipped the passkey: code={bool(code)} trace={trace}"
        code, _, trace = authorize(client, "kubectl-admin", passkey=key)
        if not code:
            return f"third approval with the passkey failed: {trace}"
        code, _, trace = authorize(client, "kubectl-admin", passkey=key, uv=False)
        if code:
            return "a passkey without user verification was accepted"
        return None if key.counter - before >= 3 else f"passkey used {key.counter - before} times"

    check("admin-prompts-passkey-every-time", every_time)

    def no_passkey():
        bad = []
        tr = tokens(login("admin-nopk"), "kubectl-admin")
        if not refused(tr):
            bad.append("member with no passkey")
        return f"got an admin token: {bad}" if bad else None

    check("admin-without-passkey-denied", no_passkey)

    def admin_non_member():
        bad = []
        for name in ("viewer-pk", "superuser", "plain"):
            key = u[name][1]
            tr = tokens(login(name), "kubectl-admin", passkey=key)
            if not refused(tr):
                bad.append(name)
        return f"{bad} got a working admin token" if bad else None

    check("admin-non-member-denied", admin_non_member)

    def no_refresh():
        key = u["admin"][1]
        tr = tokens(login("admin"), "kubectl-admin", passkey=key, scope="openid kubectl-admin offline_access")
        if tr is None:
            return "admin got no token"
        if "refresh_token" in tr:
            return "admin app issued a refresh token"
        if tr.get("expires_in", 0) > 900:
            return f"expires_in is {tr['expires_in']}"
        return None

    check("admin-gets-no-refresh-token", no_refresh)

    # --- other apps and redirects ---------------------------------------------
    def other_app():
        client = login("viewer")
        tr = tokens(client, "other", scope="openid kubectl")
        if tr is None:
            return "test app issued no token"
        claims = claims_of(id_token(tr))
        if claims["groups"] != ["Ops"] or "/application/o/other/" not in claims["iss"]:
            return f"test token is not the intended shape: {claims['iss']} {claims['groups']}"
        status = k8s(id_token(tr), "GET", "/api/v1/nodes")[0]
        return None if status == 401 else f"token from another application answered {status}"

    check("other-app-token-denied", other_app)

    def redirects():
        bad = []
        key = u["dual"][1]
        everyday = login("viewer")
        admin = login("dual")
        candidates = {
            "kubectl": ["http://127.0.0.1:18999/", "http://localhost:18000/", "http://127.0.0.1:18000/x", "http://127.0.0.1:18001/", "https://127.0.0.1:18000/", "http://127.0.0.1:18000"],
            "kubectl-admin": ["http://127.0.0.1:18000/", "http://127.0.0.1:18002/", "http://localhost:18001/", "http://127.0.0.1:18001/x"],
        }
        for app, uris in candidates.items():
            for uri in uris:
                client = everyday if app == "kubectl" else admin
                code, _, trace = authorize(client, app, passkey=key, redirect=uri)
                if code:
                    bad.append(f"{app} -> {uri}")
        return f"codes issued for unlisted redirects: {bad}" if bad else None

    check("unlisted-redirect-denied", redirects)

    def lifetime():
        provider = OAuth2Provider.objects.get(client_id="kubectl")
        original = provider.access_token_validity
        try:
            provider.access_token_validity = "hours=1"
            provider.save()
            long_token = id_token(viewer_tokens("viewer-long", scope="openid kubectl"))
            status_long = k8s(long_token, "GET", "/api/v1/nodes")[0]
        finally:
            provider.access_token_validity = original
            provider.save()
        status_ok = k8s(id_token(viewer_tokens("viewer-long", scope="openid kubectl")), "GET", "/api/v1/nodes")[0]
        if status_long != 401:
            return f"a one-hour token answered {status_long}"
        return None if status_ok == 200 else f"a ten-minute token answered {status_ok}"

    check("token-lifetime-limit-enforced", lifetime)
    return 1 if failures else 0


def mint():
    # A fresh run has no private key for the old passkey, and each driver run draws its own password.
    user, key, _ = make_user("mint", [Group.objects.get(name="Ops")], passkey=True)
    print("TOKEN " + id_token(tokens(sign_in(user, passkey=key), "kubectl", scope="openid kubectl")))


def probe(token):
    print("STATUS", k8s(None if token == "-" else token, "GET", "/api/v1/nodes")[0])


if __name__ == "__main__":
    with Tenant.objects.get(schema_name="public"):
        command = sys.argv[1] if len(sys.argv) > 1 else "main"
        if command == "main":
            wait_for(blueprints_applied, "the flows, kubectl and test blueprints to apply")
            sys.exit(main())
        elif command == "mint":
            mint()
        elif command == "probe":
            probe(sys.argv[2])
PY

docker pull "$pg_image" >/dev/null 2>&1 || { sleep 5; docker pull "$pg_image" >/dev/null; }
docker pull "$ak_image" >/dev/null 2>&1 || { sleep 5; docker pull "$ak_image" >/dev/null; }
docker pull "$k3s_image" >/dev/null 2>&1 || { sleep 5; docker pull "$k3s_image" >/dev/null; }
docker pull "$proxy_image" >/dev/null 2>&1 || { sleep 5; docker pull "$proxy_image" >/dev/null; }
docker network create "$net" >/dev/null

pg_pass=$(openssl rand -hex 16)
secret_key=$(openssl rand -hex 32)

docker run -d --name "$db" --network "$net" --network-alias db -e PGPW="$pg_pass" --entrypoint bash "$pg_image" -c '
  printf %s "$PGPW" >/tmp/pw
  initdb -D /tmp/data -U postgres -A scram-sha-256 --pwfile=/tmp/pw >/dev/null
  echo "host all all all scram-sha-256" >>/tmp/data/pg_hba.conf
  exec postgres -D /tmp/data -c listen_addresses=* -c fsync=off' >/dev/null
for _ in $(seq 1 60); do
  docker exec "$db" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$db" pg_isready -h 127.0.0.1 -U postgres >/dev/null || fail "postgres did not become ready"
docker exec -e PGPASSWORD="$pg_pass" "$db" psql -h 127.0.0.1 -U postgres -qc 'CREATE DATABASE authentik'

# allinone migrates twice, and the second version check crashes on a fresh database.
docker run -d --name "$ak" --network "$net" \
  -e AUTHENTIK_SECRET_KEY="$secret_key" \
  -e AUTHENTIK_POSTGRESQL__HOST=db \
  -e AUTHENTIK_POSTGRESQL__USER=postgres \
  -e AUTHENTIK_POSTGRESQL__PASSWORD="$pg_pass" \
  -e AUTHENTIK_POSTGRESQL__NAME=authentik \
  -e AUTHENTIK_MIGRATIONS__DANGEROUSLY_ALLOW_MULTIPLE_MAJOR_VERSION_UPGRADES=true \
  -e AUTHENTIK_DISABLE_UPDATE_CHECK=true \
  -e AUTHENTIK_ERROR_REPORTING__ENABLED=false \
  -v "$tmp/blueprints:/blueprints/custom:ro" \
  "$ak_image" allinone >/dev/null

docker run -d --name "$proxy" --network "$net" --network-alias "$host" \
  -v "$tmp/nginx.conf:/etc/nginx/conf.d/default.conf:ro" \
  -v "$tmp/server.pem:/certs/server.pem:ro" -v "$tmp/server.key:/certs/server.key:ro" \
  "$proxy_image" >/dev/null
docker cp "$tmp/ca.pem" "$ak:/tmp/ca.pem"

# The node file and drop-in are mounted where the README installs them; the node file is edited in place later.
docker run -d --name "$k3s" --network "$net" --network-alias k3s --privileged --tmpfs /run --tmpfs /var/run \
  -v "$tmp/authentication-config.yaml:/etc/rancher/k3s/authentication-config.yaml" \
  -v "$tmp/60-authentication.yaml:/etc/rancher/k3s/config.yaml.d/60-authentication.yaml:ro" \
  -v "$tmp/10-test.yaml:/etc/rancher/k3s/config.yaml.d/10-test.yaml:ro" \
  "$k3s_image" server >/dev/null

kc() { docker exec -i "$k3s" kubectl "$@"; }

wait_k3s() {
  for _ in $(seq 1 120); do
    [ "$(kc get --raw /readyz 2>/dev/null || true)" = ok ] && return 0
    sleep 2
  done
  docker logs --tail 40 "$k3s" >&2 || true
  fail "k3s did not become ready"
}

echo "INFO: waiting for k3s"
wait_k3s
kustomize build infrastructure/kubectl-auth | kc apply -f - >/dev/null

echo "INFO: waiting for authentik to start"
ready=false
for _ in $(seq 1 120); do
  [ "$(docker inspect -f '{{.State.Running}}' "$ak")" = true ] || break
  if docker exec "$ak" python -c '
import sys, urllib.request
sys.exit(0 if urllib.request.urlopen("http://127.0.0.1:9000/-/health/ready/", timeout=5).status < 300 else 1)' >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 3
done
if ! $ready; then
  docker logs --tail 40 "$ak" >&2 || true
  fail "authentik did not become ready"
fi

driver() { docker exec -i "$ak" python - "$@" <"$tmp/driver.py"; }

set +e
driver main >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
grep -E '^(INFO|PASS|FAIL):' "$tmp/out" || true
if [ "$rc" -ne 0 ]; then
  grep -v '^{' "$tmp/err" | tail -30 >&2 || true
  fail "test driver exited $rc"
fi

status_of() { driver probe "$1" 2>/dev/null | sed -n 's/^STATUS //p'; }
mint_token() { driver mint 2>/dev/null | sed -n 's/^TOKEN //p'; }
wait_status() { # token, wanted status, seconds
  local deadline=$((SECONDS + $3))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ "$(status_of "$1")" = "$2" ] && return 0
    sleep 5
  done
  return 1
}

# --- outage and reload cases, in the order they need the stack ---------------
token=$(mint_token)
[ -n "$token" ] || fail "could not mint a token for the outage cases"
[ "$(status_of "$token")" = 200 ] || fail "token refused before the outage"
docker stop "$proxy" >/dev/null
if [ "$(status_of "$token")" = 200 ]; then
  echo "PASS: cached-keys-survive-authentik-outage"
else
  fail "cached-keys-survive-authentik-outage: token refused once the issuer was unreachable"
fi

docker restart "$k3s" >/dev/null
wait_k3s
anon=$(status_of -)
down=$(status_of "$token")
[ "$anon" = 401 ] || fail "k3s-starts-with-authentik-down: anonymous answered $anon"
[ "$down" = 401 ] || fail "k3s-starts-with-authentik-down: token answered $down while the issuer was down"
docker start "$proxy" >/dev/null
wait_status "$token" 200 90 || fail "k3s-starts-with-authentik-down: token still refused 90s after the issuer came back"
echo "PASS: k3s-starts-with-authentik-down"

token=$(mint_token)
[ "$(status_of "$token")" = 200 ] || fail "token refused before the reload"
yq '.jwt = []' "$tmp/authentication-config.yaml" > "$tmp/empty-jwt.yaml"
docker exec -i "$k3s" sh -c 'cat > /etc/rancher/k3s/authentication-config.yaml' < "$tmp/empty-jwt.yaml"
wait_status "$token" 401 180 || fail "empty-jwt-reload-disables-sign-in: token still accepted 180s after the reload"
[ "$(status_of -)" = 401 ] || fail "empty-jwt-reload-disables-sign-in: anonymous not denied after the reload"
[ "$(kc get nodes -o name | wc -l | tr -d ' ')" -ge 1 ] || fail "empty-jwt-reload-disables-sign-in: the node's own credentials stopped working"
echo "PASS: empty-jwt-reload-disables-sign-in"

for c in "${cases[@]}"; do
  grep -qx "PASS: $c" "$tmp/out" || fail "no PASS line for $c"
done
echo "OK: all $((${#cases[@]} + ${#late_cases[@]})) cases passed"
