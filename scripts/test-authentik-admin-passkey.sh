#!/usr/bin/env bash

# Signs in against the pinned Authentik in Docker, with the real login-session and flows blueprints applied.
# usage: scripts/test-authentik-admin-passkey.sh   (needs docker, yq)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

run_id="akpk-$$"
tmp=$(mktemp -d)
net="$run_id-net"
db="$run_id-db"
ak="$run_id-ak"

cleanup() {
  docker rm -f "$ak" "$db" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

cases=(
  superuser-no-device-denied
  superuser-totp-only-denied
  ops-non-superuser-no-passkey-denied
  superuser-passkey-ok-7d-session
  passkey-without-user-verification-denied
  other-users-passkey-denied
  regular-user-password-only-ok-90d-session
  non-admin-totp-still-prompted
  policy-return-false-restores-totp-login
  blueprint-reapply-successful
)

ak_tag=$(yq '.spec.values.global.image.tag // ""' apps/prod/authentik/authentik.hr.yaml)
[ -n "$ak_tag" ] || ak_tag=$(yq '.spec.chart.spec.version' apps/base/authentik/authentik.hr.yaml)
case "$ak_tag" in "" | null) fail "could not derive the Authentik version from apps/base/authentik/authentik.hr.yaml" ;; esac
ak_image=ghcr.io/goauthentik/server:$ak_tag
pg_image=$(yq -r '.spec.values.cluster.imageName' apps/base/authentik/postgres.hr.yaml)
echo "INFO: authentik $ak_image"
echo "INFO: postgres $pg_image"

# The policy matches the Ops group by name, so the group blueprint must keep that name.
ops_name=$(yq -r '.data["ops-group.yaml"]' apps/prod/authentik/blueprints/groups/ops-group.blueprint.yaml |
  yq -r '.entries[] | select(.id == "ops-group") | .identifiers.name')
[ "$ops_name" = Ops ] || fail "ops-group blueprint names the group '$ops_name', the policy expects 'Ops'"

# Extract the real ConfigMap payloads exactly as the chart mounts them.
mkdir -p "$tmp/blueprints"
for name in login-session flows; do
  src=apps/prod/authentik/blueprints/$name/$name.blueprint.yaml
  yq -r '.data | to_entries | .[0] | .key' "$src" >"$tmp/key"
  yq -r '.data | to_entries | .[0] | .value' "$src" >"$tmp/blueprints/$(cat "$tmp/key")"
done
chmod 755 "$tmp" "$tmp/blueprints"
chmod 644 "$tmp"/blueprints/*
ls "$tmp/blueprints" | sed 's/^/INFO: blueprint /'

cat >"$tmp/driver.py" <<'PY'
import base64
import hashlib
import hmac
import json
import os
import struct
import subprocess
import sys
import time
from datetime import timedelta

sys.path.insert(0, "/authentik")
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")

import cbor2
import django
import httpx
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

django.setup()

from django.utils.timezone import now

from authentik.blueprints.models import BlueprintInstance
from authentik.blueprints.v1.tasks import apply_blueprint
from authentik.core.models import AuthenticatedSession, Group, User
from authentik.flows.models import Flow
from authentik.policies.expression.models import ExpressionPolicy
from authentik.stages.authenticator_totp.models import TOTPDevice
from authentik.stages.authenticator_webauthn.models import WebAuthnDevice
from authentik.tenants.models import Tenant

BASE = "http://127.0.0.1:9000"
HOST = "authentik.test"
ORIGIN = f"http://{HOST}"
FLOWS = ["authentication-flow", "default-authentication-flow"]
PASSWORD = "Pw-" + os.urandom(12).hex()
POLICY = "admin-passkey-required"
DAY = 86400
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

    def assertion(self, options: dict, user_verified: bool = True) -> dict:
        client_data = json.dumps(
            {
                "type": "webauthn.get",
                "challenge": options["challenge"],
                "origin": ORIGIN,
                "crossOrigin": False,
            }
        ).encode()
        self.counter += 1
        flags = 0x01 | (0x04 if user_verified else 0)
        auth_data = (
            hashlib.sha256(options["rpId"].encode()).digest()
            + bytes([flags])
            + struct.pack(">I", self.counter)
        )
        signature = self.key.sign(
            auth_data + hashlib.sha256(client_data).digest(), ec.ECDSA(hashes.SHA256())
        )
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


def totp_code(device: TOTPDevice) -> str:
    counter = int(time.time() // device.step)
    digest = hmac.new(bytes.fromhex(device.key), struct.pack(">Q", counter), "sha1").digest()
    offset = digest[-1] & 15
    number = struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF
    return str(number % 10**device.digits).zfill(device.digits)


class Outcome:
    def __init__(self, signed_in, trace, detail):
        self.signed_in = signed_in
        self.trace = trace
        self.detail = detail

    def __str__(self):
        state = "signed in" if self.signed_in else "not signed in"
        return f"{state} via {' > '.join(self.trace)} ({self.detail})"


def sign_in(flow, username, passkey=None, user_verified=True, totp=None, remember=True):
    """Drive the flow executor API like the browser does and report whether a session resulted."""
    client = httpx.Client(
        base_url=BASE, headers={"Host": HOST}, timeout=60, follow_redirects=True
    )
    path = f"/api/v3/flows/executor/{flow}/"
    challenge = client.get(path).json()
    trace = []
    detail = ""
    for _ in range(10):
        component = challenge.get("component")
        trace.append(component)
        errors = challenge.get("response_errors")
        if errors:
            detail = json.dumps(errors)
            break
        if component == "ak-stage-identification":
            body = {"uid_field": username, "password": PASSWORD}
        elif component == "ak-stage-password":
            body = {"password": PASSWORD}
        elif component == "ak-stage-authenticator-validate":
            kinds = {c["device_class"]: c for c in challenge["device_challenges"]}
            if passkey is not None and "webauthn" in kinds:
                options = kinds["webauthn"]["challenge"]
                assert options["userVerification"] == "required", options
                body = {"webauthn": passkey.assertion(options, user_verified)}
            elif totp is not None and "totp" in kinds:
                body = {"code": totp_code(totp)}
            else:
                detail = f"no usable device in {sorted(kinds)}"
                break
        elif component == "ak-stage-user-login":
            body = {"remember_me": remember}
        else:
            detail = challenge.get("error_message") or json.dumps(challenge)[:200]
            break
        challenge = client.post(path, json={"component": component, **body}).json()
    me = client.get("/api/v3/core/users/me/")
    signed_in = me.status_code == 200 and me.json()["user"]["username"] == username
    outcome = Outcome(signed_in, trace, detail)
    print(f"INFO: {flow} {username}: {outcome}", flush=True)
    return outcome


def session_seconds(username) -> float:
    sessions = AuthenticatedSession.objects.filter(user__username=username).select_related("session")
    expiry = max(s.session.expires for s in sessions)
    return (expiry - now()).total_seconds()


_users = {}


def make_user(username, groups=(), totp=False, passkey=False):
    if username in _users:
        return _users[username]
    user = User.objects.create(username=username, name=username, email=f"{username}@example.test")
    user.set_password(PASSWORD)
    user.save()
    for group in groups:
        group.users.add(user)
    device = None
    if totp:
        device = TOTPDevice.objects.create(user=user, name="totp", confirmed=True)
    key = None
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
    _users[username] = (user, device, key)
    return _users[username]


def check(name, flows_to_check):
    """flows_to_check(flow) returns None when the flow behaves, or a message when it doesn't."""
    bad = []
    for flow in FLOWS:
        try:
            problem = flows_to_check(flow)
        except Exception as exc:  # a broken client must fail the case, not end the run
            problem = f"error: {exc!r}"[:400]
        if problem:
            bad.append(f"{flow}: {problem}")
    if bad:
        failures.append(name)
        for line in bad:
            print(f"FAIL: {name}: {line}", flush=True)
    else:
        print(f"PASS: {name}", flush=True)


def expect_denied(user, **kwargs):
    def run(flow):
        outcome = sign_in(flow, user(flow)[0].username, **kwargs)
        return None if not outcome.signed_in else f"signed in but must be denied ({outcome})"

    return run


def tag(flow):
    return "new" if flow == "authentication-flow" else "old"


def wait_for(condition, what, seconds=300):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if condition():
            return
        time.sleep(3)
    raise SystemExit(f"FAIL: timed out waiting for {what}")


OURS = ["clean-slug-flows", "login-session-remember-me"]


def blueprints_applied():
    """Our blueprints need upstream's default flow, so re-send one that lost the race, as an admin would."""
    statuses = dict(BlueprintInstance.objects.filter(name__in=OURS).values_list("name", "status"))
    if len(statuses) == len(OURS) and set(statuses.values()) == {"successful"}:
        return True
    upstream = BlueprintInstance.objects.filter(
        name="Default - Authentication flow", status="successful"
    ).exists()
    if upstream:
        for instance in BlueprintInstance.objects.filter(name__in=OURS, status="error"):
            apply_blueprint.send_with_options(args=(instance.pk,), rel_obj=instance)
    return False


def main():
    super_group = Group.objects.create(name="test-superusers", is_superuser=True)
    child_group = Group.objects.create(name="test-superusers-child")
    child_group.parents.add(super_group)
    ops = Group.objects.get_or_create(name="Ops", defaults={"is_superuser": False})[0]
    plain = Group.objects.create(name="test-users")

    def u(role, groups=(), **kw):
        return lambda flow: make_user(f"{role}-{tag(flow)}", groups, **kw)

    su_nodev = u("su-nodev", [child_group])  # superuser only through a parent group
    su_totp = u("su-totp", [super_group], totp=True)
    ops_nopk = u("ops-nopk", [ops], totp=True)
    su_pk = u("su-pk", [super_group], passkey=True, totp=True)
    su_pk_other = u("su-pk-other", [super_group], passkey=True)
    plain_totp = u("plain-totp", [plain], totp=True)

    check("superuser-no-device-denied", expect_denied(su_nodev))
    check("superuser-totp-only-denied", lambda f: expect_denied(su_totp, totp=su_totp(f)[1])(f))
    check("ops-non-superuser-no-passkey-denied", lambda f: expect_denied(ops_nopk, totp=ops_nopk(f)[1])(f))

    def passkey_ok(flow):
        user, _, key = su_pk(flow)
        out = sign_in(flow, user.username, passkey=key)
        if not out.signed_in:
            return f"passkey sign-in failed ({out})"
        left = session_seconds(user.username)
        if abs(left - 7 * DAY) > 3600:
            return f"remembered session lasts {left / DAY:.2f} days, want 7"

    check("superuser-passkey-ok-7d-session", passkey_ok)

    def no_uv(flow):
        user, _, key = su_pk(flow)
        out = sign_in(flow, user.username, passkey=key, user_verified=False)
        return None if not out.signed_in else f"signed in without user verification ({out})"

    check("passkey-without-user-verification-denied", no_uv)

    def other_key(flow):
        victim = su_pk_other(flow)[0]
        thief_key = su_pk(flow)[2]
        out = sign_in(flow, victim.username, passkey=thief_key)
        return None if not out.signed_in else f"signed in with another user's passkey ({out})"

    check("other-users-passkey-denied", other_key)

    def regular_user(flow):
        user, _, _ = make_user("regular-user", [plain])
        out = sign_in(flow, user.username)
        if not out.signed_in:
            return f"password-only sign-in failed ({out})"
        left = session_seconds(user.username)
        if abs(left - 90 * DAY) > 3600:
            return f"remembered session lasts {left / DAY:.2f} days, want 90"

    check("regular-user-password-only-ok-90d-session", regular_user)

    def non_admin_totp(flow):
        user, device, _ = plain_totp(flow)
        no_code = sign_in(flow, user.username)
        if no_code.signed_in or "ak-stage-authenticator-validate" not in no_code.trace:
            return f"TOTP was not asked for ({no_code})"
        out = sign_in(flow, user.username, totp=device)
        return None if out.signed_in else f"password + TOTP failed ({out})"

    check("non-admin-totp-still-prompted", non_admin_totp)

    policy = ExpressionPolicy.objects.get(name=POLICY)
    enforced = policy.expression
    policy.expression = "return False"
    policy.save()

    def switched_off(flow):
        user, device, _ = su_totp(flow)
        out = sign_in(flow, user.username, totp=device)
        if not out.signed_in:
            return f"superuser password + TOTP refused with the policy off ({out})"
        out = sign_in(flow, su_nodev(flow)[0].username)
        if not out.signed_in:
            return f"superuser password-only refused with the policy off ({out})"
        left = session_seconds(user.username)
        if abs(left - 90 * DAY) > 3600:
            return f"remembered session lasts {left / DAY:.2f} days, want 90"

    check("policy-return-false-restores-totp-login", switched_off)

    instance = BlueprintInstance.objects.get(name="clean-slug-flows")
    results = []
    for _ in range(2):
        proc = subprocess.run(
            ["ak", "apply_blueprint", instance.path], capture_output=True, text=True
        )
        results.append(proc.returncode)
    applied_before = instance.last_applied
    apply_blueprint.send_with_options(args=(instance.pk,), rel_obj=instance)

    def worker_applied():
        instance.refresh_from_db()
        return instance.last_applied and instance.last_applied > applied_before

    wait_for(worker_applied, "the worker to re-apply clean-slug-flows", seconds=120)
    policy.refresh_from_db()
    reapplied = policy.expression == enforced

    def reapply_check(flow):
        if results != [0, 0]:
            return f"apply_blueprint exit codes {results}"
        if instance.status != "successful":
            return f"clean-slug-flows status is {instance.status} after re-apply"
        if not reapplied:
            return "re-applying did not restore the enforced policy expression"
        user, device, _ = su_totp(flow)
        out = sign_in(flow, user.username, totp=device)
        return None if not out.signed_in else f"superuser TOTP signed in after re-apply ({out})"

    check("blueprint-reapply-successful", reapply_check)
    return 1 if failures else 0


if __name__ == "__main__":
    with Tenant.objects.get(schema_name="public"):
        wait_for(blueprints_applied, "the flows and login-session blueprints to apply")
        sys.exit(main())
PY

docker pull "$pg_image" >/dev/null 2>&1 || { sleep 5; docker pull "$pg_image" >/dev/null; }
docker pull "$ak_image" >/dev/null 2>&1 || { sleep 5; docker pull "$ak_image" >/dev/null; }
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

set +e
docker exec -i "$ak" python - <"$tmp/driver.py" >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
grep -E '^(INFO|PASS|FAIL):' "$tmp/out" || true
if [ "$rc" -ne 0 ]; then
  grep -v '^{' "$tmp/err" | tail -30 >&2 || true
  fail "test driver exited $rc"
fi
for c in "${cases[@]}"; do
  grep -qx "PASS: $c" "$tmp/out" || fail "no PASS line for $c"
done
echo "OK: all ${#cases[@]} cases passed on both flows"
