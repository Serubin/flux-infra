#!/usr/bin/env bash

# Offline test of the restore drills: the Authentik drill pod, and the Vaultwarden guard script, check pod and manifests.
# usage: scripts/test-restore-drills.sh   (needs docker, kustomize, yq, openssl, zsh)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
# shellcheck source=lib/k3s.sh
. scripts/lib/k3s.sh

run_id="drills-$$"
tmp=$(mktemp -d)
bk_vol="$run_id-backups"
srv="$run_id-src"
cleanup() {
  docker rm -f "$srv" >/dev/null 2>&1 || true
  k3s_stop
  docker volume rm -f "$bk_vol" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

drill=infrastructure/backup/authentik-restore-drill.pod.yaml
cnpg_image=$(yq -r '.spec.jobTemplate.spec.template.spec.containers[0].image' infrastructure/backup/cnpg-backup.cronjob.yaml)

echo "INFO - Authentik drill manifest"
assert_eq "$(yq -r '.spec.containers[0].image' "$drill")" "$cnpg_image" "drill image tracks the CronJob"
assert_eq "$(yq -r '.metadata.labels.app' "$drill")" cnpg-backup "drill label (what the dump volume policy admits)"
assert_eq "$(yq -r '.spec.automountServiceAccountToken' "$drill")" false "service account token"
assert_eq "$(yq -r '.spec.serviceAccountName // "unset"' "$drill")" unset "serviceAccountName"
# Any map key naming a Secret: volume source, envFrom, secretKeyRef, projected source.
secret_refs=$(yq -o=json '.' "$drill" | { grep -ciE '"(secret|secretRef|secretKeyRef|secretName)":' || [ $? -eq 1 ]; })
assert_eq "$secret_refs" 0 "Secret references in the drill"
script=$(yq -r '.spec.containers[0].command[2]' "$drill")
printf '%s\n' "$script" >"$tmp/drill.sh"
case "$script" in *-cnpg-cluster-*) fail "the drill script names a live database host" ;; esac
case "$script" in *127.0.0.1*) ;; *) fail "the drill script does not use 127.0.0.1" ;; esac
echo "PASS authentik-manifest"

echo "INFO - Authentik drill against a synthetic dump (no network)"
docker pull "$cnpg_image" >/dev/null 2>&1 || { sleep 5; docker pull "$cnpg_image" >/dev/null; }
docker volume create "$bk_vol" >/dev/null
docker run -d --name "$srv" -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" "$cnpg_image" >/dev/null
for _ in $(seq 1 60); do docker exec "$srv" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break; sleep 1; done
docker exec "$srv" pg_isready -h 127.0.0.1 -U postgres >/dev/null || fail "source postgres did not become ready"
psql_src() { docker exec -i "$srv" psql -U postgres -v ON_ERROR_STOP=1 -q "$@"; }
psql_src -d postgres <<'SQL'
CREATE ROLE authentik LOGIN;
CREATE DATABASE authentik OWNER authentik;
SQL
psql_src -d authentik <<'SQL'
SET ROLE authentik;
CREATE TABLE authentik_core_user (id serial PRIMARY KEY, username text);
CREATE TABLE authentik_core_group (id serial PRIMARY KEY, name text);
INSERT INTO authentik_core_user (username) SELECT 'user' || n FROM generate_series(1, 3) n;
INSERT INTO authentik_core_group (name) SELECT 'group' || n FROM generate_series(1, 2) n;
SQL
dump() { # file-name
  docker exec "$srv" sh -c "mkdir -p /out && pg_dump -U postgres -d authentik -Fc -f /out/$1"
}
dump authentik-20260101-000000.dump
psql_src -d authentik -c "INSERT INTO authentik_core_user (username) VALUES ('later')"
sleep 1
dump authentik-20260102-000000.dump
docker exec "$srv" sh -c 'touch -d "2026-01-01 00:00:00" /out/authentik-20260101-000000.dump'
docker exec "$srv" sh -c 'mkdir -p /mnt/authentik; cp -p /out/*.dump /mnt/authentik/'
# Copy the dumps into the volume through a container that shares nothing else with the source.
docker cp "$srv:/mnt/authentik" "$tmp/authentik-dumps"
docker run --rm --user 0 -v "$bk_vol:/backups" -v "$tmp/authentik-dumps:/in:ro" --entrypoint sh "$cnpg_image" -c 'mkdir -p /backups/authentik && cp -p /in/*.dump /backups/authentik/'

out=$(docker run --rm --network none --user 70 --entrypoint sh --tmpfs /scratch:rw,uid=70,gid=70,mode=700 \
  -v "$bk_vol:/backups:ro" -v "$tmp/drill.sh:/drill.sh:ro" "$cnpg_image" /drill.sh 2>&1) || { printf '%s\n' "$out" >&2; fail "the drill exited non-zero"; }
printf '%s\n' "$out" | grep -qx 'restoring authentik-20260102-000000.dump' || fail "the drill did not pick the newest dump: $out"
printf '%s\n' "$out" | grep -qx 'authentik_core_user 4' || fail "user row count missing or wrong: $out"
printf '%s\n' "$out" | grep -qx 'authentik_core_group 2' || fail "group row count missing or wrong: $out"
printf '%s\n' "$out" | grep -qx 'drill complete' || fail "the drill did not finish: $out"
case "$out" in *user1*|*group1*) fail "row contents reached the log" ;; esac
echo "PASS authentik-drill"
docker rm -f "$srv" >/dev/null

echo "INFO - Vaultwarden label and cleanup guard against a stub kubectl"
scratch=vaultwarden-restore-drill
guard=scripts/vaultwarden-restore-drill.sh
mkdir "$tmp/bin"
cat >"$tmp/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
answer() { [ "$1" != ERR ] || exit 1; printf '%s' "$1"; }
case "$*" in
  *" delete "* | "delete "* | *" label "* | "label "* | *--ignore-not-found*) ;;
  *"get pod -l app.kubernetes.io/name=vaultwarden -o name"*) answer "$STUB_PODS" ;;
  *"get pod/vaultwarden-6f5d8c9b7d-q2wzn "*exclude-from-backup*) answer "$STUB_POD_LABEL" ;;
  *"get pod/vaultwarden-6f5d8c9b7d-h7kfm "*exclude-from-backup*) answer "$STUB_POD2_LABEL" ;;
  *"get pvc "*exclude-from-backup*) answer "$STUB_PVC_LABEL" ;;
  *"get pv "*exclude-from-backup*) answer "$STUB_PV_LABEL" ;;
  "-n vaultwarden-restore-drill get pvc "*) answer "$STUB_PV" ;;
  "-n default get pvc "*) answer "$STUB_LIVE_PV" ;;
  "get pv $STUB_LIVE_PV "*volumeHandle*) answer "$STUB_LIVE_LH" ;;
  "get pv "*volumeHandle*) answer "$STUB_LH" ;;
  "get pv "*claimRef*) answer "$STUB_CLAIM_NS" ;;
  *) echo "unexpected: kubectl $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$tmp/bin/kubectl"
stub() { # [VAR=value...] command...: runs with the stub first in PATH and a good set of answers
  : >"$tmp/kubectl.log"
  env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/kubectl.log" STUB_PV=pv-new STUB_LIVE_PV=pv-live \
    STUB_LH=lh-new STUB_LIVE_LH=lh-live STUB_CLAIM_NS="$scratch" \
    STUB_PODS=pod/vaultwarden-6f5d8c9b7d-q2wzn STUB_POD_LABEL=true STUB_POD2_LABEL=true STUB_PVC_LABEL=true STUB_PV_LABEL=true "$@"
}
changes() { grep -E '(^| )(delete|label) ' "$tmp/kubectl.log" || true; }

refused() { # description, namespace argument, [VAR=value...]
  local what=$1 ns=$2 action
  shift 2
  for action in label cleanup; do
    if stub "$@" bash "$guard" "$action" "$ns" >/dev/null 2>&1; then fail "$action succeeded with $what"; fi
    assert_eq "$(changes)" "" "$action changes with $what"
  done
}
refused "the live volume" "$scratch" STUB_PV=pv-live
refused "the live Longhorn volume" "$scratch" STUB_LH=lh-live
for var in STUB_PV STUB_LIVE_PV STUB_LH STUB_LIVE_LH STUB_CLAIM_NS; do
  refused "an empty $var" "$scratch" "$var="
  refused "a failed lookup of $var" "$scratch" "$var=ERR"
done
refused "a claimRef in another namespace" "$scratch" STUB_CLAIM_NS=default
refused "the live namespace" default
refused "no namespace" ""

stub bash "$guard" label "$scratch" >/dev/null || fail "label refused the good case"
assert_eq "$(changes)" "-n $scratch label pod,pvc -l app.kubernetes.io/name=vaultwarden velero.io/exclude-from-backup=true
label pv pv-new velero.io/exclude-from-backup=true" "label commands"
for var in STUB_POD_LABEL STUB_PVC_LABEL STUB_PV_LABEL; do
  for value in "" ERR; do
    if out=$(stub "$var=$value" bash "$guard" label "$scratch" 2>&1); then fail "label succeeded with $var='$value'"; fi
    case "$out" in *"FAILED: "*exclude-from-backup*) ;; *) fail "label with $var='$value' did not say what is missing: $out" ;; esac
  done
done
two_pods="STUB_PODS=pod/vaultwarden-6f5d8c9b7d-q2wzn
pod/vaultwarden-6f5d8c9b7d-h7kfm"
stub "$two_pods" bash "$guard" label "$scratch" >/dev/null || fail "label refused two labelled pods"
for bad in STUB_PODS= STUB_PODS=ERR STUB_POD2_LABEL=; do
  if stub "$two_pods" "$bad" bash "$guard" label "$scratch" >/dev/null 2>&1; then fail "label succeeded with $bad"; fi
done
stub bash "$guard" cleanup "$scratch" >/dev/null || fail "cleanup refused the good case"
assert_eq "$(changes)" "delete namespace $scratch
delete pv pv-new
-n longhorn-system delete volumes.longhorn.io lh-new" "cleanup commands"

# The runbook's blocks, fed to zsh line by line as a paste would be: a failed line does not stop the next one.
drill_docs=$(awk '/^### Restore drill/{f=1} /^## Verification/{f=0} f' infrastructure/velero/README.md)
if printf '%s\n' "$drill_docs" | grep -E 'kubectl .*(delete|label) '; then fail "the runbook changes volumes without the guard"; fi
step_block() { # step-number
  printf '%s\n' "$drill_docs" | awk -v step="^$1\\\\. " '$0 ~ step {s=1; next} s && /^ *```bash/ {b=1; next} b && /^ *```/ {exit} b'
}
for step in 4 7; do
  step_block "$step" | grep -q "$guard" || fail "runbook step $step does not call the guard"
  step_block "$step" | stub STUB_PV=pv-live zsh -f >/dev/null 2>&1 || true
  assert_eq "$(changes)" "" "runbook step $step pasted with the live volume"
done
echo "PASS live-volume-guard"

echo "INFO - Vaultwarden check pod"
check=infrastructure/velero/restore-drills/vaultwarden-sqlite-check.pod.yaml
check_image=$(yq -r '.spec.containers[0].image' "$check")
yq -r '.spec.containers[0].command[3]' "$check" >"$tmp/check.py"
docker pull "$check_image" >/dev/null 2>&1 || { sleep 5; docker pull "$check_image" >/dev/null; }
# run_check <python that builds /data>: prints the check's output and returns its status.
run_check() {
  docker run --rm --network none --tmpfs /data -v "$tmp/check.py:/check.py:ro" "$check_image" \
    sh -c 'python -I -c "$1" && exec python -I /check.py' sh "$1" 2>&1
}
db='import sqlite3; c = sqlite3.connect("/data/db_20260101_000000.sqlite3")'
out=$(run_check "$db; c.execute('CREATE TABLE users (id)'); c.execute('INSERT INTO users VALUES (1)'); c.commit()") || fail "the check failed on a good snapshot: $out"
printf '%s\n' "$out" | grep -qx 'rows users 1' || fail "row count missing: $out"
check_fails() { # expected-message, python
  local out
  if out=$(run_check "$2"); then fail "the check passed where it should report '$1': $out"; fi
  case "$out" in *"$1"*) ;; *) fail "expected '$1', got: $out" ;; esac
}
check_fails "no db_*.sqlite3 snapshot" "pass"
check_fails "is empty" "$db; c.execute('CREATE TABLE users (id)'); c.commit(); open('/data/db_20260102_000000.sqlite3', 'w')"
check_fails "has no tables" "$db; c.execute('PRAGMA user_version = 1')"
# A NULL in a column the schema then declares NOT NULL: opens fine, fails integrity_check.
check_fails "failed the integrity check" "$db; c.execute('CREATE TABLE users (id)'); c.execute('INSERT INTO users VALUES (NULL)'); c.execute('PRAGMA writable_schema = 1'); c.execute(\"UPDATE sqlite_master SET sql = 'CREATE TABLE users (id NOT NULL)' WHERE name = 'users'\"); c.commit()"
echo "PASS check-pod"

echo "INFO - Vaultwarden scratch manifests in k3s"
k3s_start "$run_id-k3s"
kustomize build infrastructure/velero/restore-drills/vaultwarden | kc_stdin apply -f - >/dev/null
assert_eq "$(kc get ns "$scratch" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" baseline "scratch namespace label"
assert_eq "$(kc -n "$scratch" get networkpolicy deny-all -o jsonpath='{.spec.policyTypes}')" '["Ingress","Egress"]' "deny-all policy types"
assert_eq "$(kc -n "$scratch" get networkpolicy deny-all -o jsonpath='{.spec.ingress}{.spec.egress}')" "" "deny-all rules"
for _ in $(seq 1 30); do kc -n "$scratch" get sa vaultwarden-svc >/dev/null 2>&1 && break; sleep 1; done

pod_with_sa() { # pod-name
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $scratch
  labels:
    app.kubernetes.io/name: vaultwarden
spec:
  serviceAccountName: vaultwarden-svc
  containers:
    - name: vaultwarden
      image: registry.k8s.io/pause:3.10
YAML
}
pod_with_sa restored | kc_stdin apply -f - >/dev/null || fail "a pod using vaultwarden-svc was not admitted"
kc -n "$scratch" delete sa vaultwarden-svc >/dev/null
if err=$(pod_with_sa no-account | kc_stdin apply -f - 2>&1); then fail "a pod was admitted without its ServiceAccount"; fi
case "$err" in *vaultwarden-svc*) ;; *) fail "pod rejected for another reason: $err" ;; esac
echo "PASS scratch-serviceaccount"

# Both hand-applied pods must pass the baseline level the scratch namespace enforces.
yq '.metadata.namespace = "'"$scratch"'"' infrastructure/velero/restore-drills/vaultwarden-sqlite-check.pod.yaml |
  kc_stdin create --dry-run=server -f - >/dev/null || fail "the sqlite check pod is not valid at baseline"
yq '.metadata.namespace = "'"$scratch"'"' "$drill" | kc_stdin create --dry-run=server -f - >/dev/null || fail "the Authentik drill pod is not valid at baseline"
echo "PASS pod-validity"

echo "All restore drill checks passed."
