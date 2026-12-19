#!/usr/bin/env bash

# Offline end-to-end test of the vaultwarden Velero pre-backup hook against the pinned image in Docker.
# usage: scripts/test-vaultwarden-backup.sh   (needs docker, kustomize, yq)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

run_id="vwbk-$$"
tmp=$(mktemp -d)
data_vol="$run_id-data"
restore_vol="$run_id-restore"
full_vol="$run_id-full"
full="$run_id-full-disk"
vw="$run_id-vw"
vw_restore="$run_id-vw-restore"
sq="$run_id-sqlite"
cleanup() {
  docker rm -f "$vw" "$vw_restore" "$sq" "$full" >/dev/null 2>&1 || true
  docker volume rm -f "$data_vol" "$restore_vol" "$full_vol" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

# The bytes tested below must be the bytes Flux deploys.
rendered="$tmp/rendered.yaml"
kustomize build apps/prod --load-restrictor=LoadRestrictionsNone >"$rendered"
sel='select(.kind=="ConfigMap" and .metadata.name=="vaultwarden-backup-hook")'
count=$(yq ea "[$sel] | length" "$rendered")
assert_eq "$count" 1 "vaultwarden-backup-hook ConfigMaps in apps/prod"
opt_out=$(yq "$sel | .metadata.annotations[\"kustomize.toolkit.fluxcd.io/substitute\"] == \"disabled\"" "$rendered")
assert_eq "$opt_out" true "prod-apps substitution opt-out on the hook ConfigMap"
yq -r "$sel | .data[\"pre-backup.sh\"]" "$rendered" >"$tmp/pre-backup.sh"
[ -s "$tmp/pre-backup.sh" ] || fail "could not extract the hook script"

hr='select(.kind=="HelmRelease" and .metadata.name=="vaultwarden") | .spec.values'
image=$(yq -r "$hr | .image.registry + \"/\" + .image.repository + \":\" + .image.tag" "$rendered")
assert_eq "$(yq -r "$hr | .podAnnotations[\"pre.hook.backup.velero.io/on-error\"]" "$rendered")" Continue "hook on-error"
cmd=$(yq -r "$hr | .podAnnotations[\"pre.hook.backup.velero.io/command\"]" "$rendered")
assert_eq "$cmd" '["/bin/sh", "/etc/vaultwarden-backup-hook/pre-backup.sh"]' "hook command"
assert_eq "$(yq -r "$hr | .podAnnotations[\"pre.hook.backup.velero.io/container\"]" "$rendered")" vaultwarden "hook container"

echo "INFO - image $image"
docker pull "$image" >/dev/null 2>&1 || { sleep 5; docker pull "$image" >/dev/null; }

wait_alive() {
  for _ in $(seq 1 60); do
    docker exec "$1" wget -qO- http://127.0.0.1:80/alive >/dev/null 2>&1 && return 0
    sleep 1
  done
  docker logs "$1" 2>&1 | tail -20 >&2
  fail "$1 did not become ready"
}

docker volume create "$data_vol" >/dev/null
docker volume create "$restore_vol" >/dev/null
docker run -d --name "$vw" -v "$data_vol:/data" "$image" >/dev/null
wait_alive "$vw"
docker cp "$tmp/pre-backup.sh" "$vw:/tmp/pre-backup.sh"
hook() { docker exec "$vw" /bin/sh /tmp/pre-backup.sh; }
snapshots() { docker exec "$vw" sh -c 'ls -1 /data | grep -E "^db_[0-9]{8}_[0-9]{6}\.sqlite3$" | sort'; }

# The image has no sqlite3, so a second container shares the volume to write rows and check the copy.
docker run -d --name "$sq" -v "$data_vol:/data" -v "$restore_vol:/restore" alpine:3 sleep 3600 >/dev/null
docker exec "$sq" apk add -q --no-cache sqlite >/dev/null
sql() { docker exec "$sq" sqlite3 "$@"; }
sql /data/db.sqlite3 'CREATE TABLE drill_rows (id INTEGER PRIMARY KEY, note TEXT)'
add_rows() { sql /data/db.sqlite3 "INSERT INTO drill_rows (note) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < $1) SELECT 'row ' || i FROM n"; }

echo "INFO - three hook runs"
add_rows 100
hook >/dev/null || fail "first hook run failed"
sleep 1
add_rows 50
hook >/dev/null || fail "second hook run failed"
add_rows 25
hook >/dev/null || fail "third hook run failed"
expected=175

assert_eq "$(snapshots | wc -l | tr -d ' ')" 2 "snapshots kept"
for f in db.sqlite3 rsa_key.pem; do
  docker exec "$vw" test -f "/data/$f" || fail "hook removed /data/$f"
done
newest=$(snapshots | tail -1)
echo "PASS snapshots-kept"

echo "INFO - two overlapping runs (the Velero schedules fire together at 02:00)"
docker exec "$vw" sh -c '/bin/sh /tmp/pre-backup.sh >/dev/null & a=$!; /bin/sh /tmp/pre-backup.sh >/dev/null & b=$!; wait $a && wait $b' || fail "overlapping hook runs failed"
assert_eq "$(snapshots | wc -l | tr -d ' ')" 2 "snapshots kept after overlapping runs"
newest=$(snapshots | tail -1)
echo "PASS overlapping-runs"

echo "INFO - a failing backup command exits non-zero and prunes nothing"
printf '#!/bin/sh\nexit 1\n' >"$tmp/failing-vaultwarden"
chmod 755 "$tmp/failing-vaultwarden"
before=$(snapshots)
docker run --rm --entrypoint /bin/sh -v "$data_vol:/data" -v "$tmp/failing-vaultwarden:/vaultwarden:ro" \
  -v "$tmp/pre-backup.sh:/pre-backup.sh:ro" "$image" /pre-backup.sh >/dev/null 2>&1 && fail "hook succeeded with a failing backup command"
assert_eq "$(snapshots)" "$before" "snapshots after a failed run"
echo "PASS failure-keeps-snapshots"

echo "INFO - a really full disk (small tmpfs)"
docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=12m "$full_vol" >/dev/null
# The tmpfs lives only while a container mounts it.
docker run -d --name "$full" -v "$full_vol:/data" alpine:3 sleep 3600 >/dev/null
docker exec "$full" apk add -q --no-cache sqlite >/dev/null
docker exec "$full" sqlite3 /data/db.sqlite3 'CREATE TABLE t (b BLOB); INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) SELECT randomblob(1024) FROM n'
full_hook() { docker run --rm --entrypoint /bin/sh -v "$full_vol:/data" -v "$tmp/pre-backup.sh:/pre-backup.sh:ro" "$@" "$image" /pre-backup.sh; }
full_snapshots() { docker exec "$full" sh -c 'cd /data && ls -l db_* | awk "{print \$5, \$NF}"'; }
full_hook >/dev/null || fail "first hook run on the small volume failed"
sleep 1
full_hook >/dev/null || fail "second hook run on the small volume failed"
good=$(full_snapshots)
docker exec "$full" sh -c 'dd if=/dev/zero of=/data/filler bs=4k 2>/dev/null || true'
for run in first second; do
  if out=$(full_hook 2>&1); then fail "$run hook run succeeded on a full disk"; fi
  case "$out" in *full*) ;; *) fail "$run full-disk run failed for another reason: $out" ;; esac
  assert_eq "$(full_snapshots)" "$good" "snapshots after the $run full-disk run"
done
docker exec "$full" rm /data/filler
echo "PASS full-disk"

echo "INFO - empty files are not counted as snapshots"
docker exec "$full" sh -c ': >/data/db_29990101_000000.sqlite3; : >/data/db_29990101_000001.sqlite3'
full_hook -v "$tmp/failing-vaultwarden:/vaultwarden:ro" >/dev/null 2>&1 && fail "hook succeeded with a failing backup command"
assert_eq "$(full_snapshots | grep -v '^0 ')" "$good" "good snapshots beside empty files"
echo "PASS empty-files-not-counted"

echo "INFO - a failed attempt removes the file it created and no other"
printf '#!/bin/sh\necho partial >data/db_29990102_000000.sqlite3\nexit 1\n' >"$tmp/partial-vaultwarden"
chmod 755 "$tmp/partial-vaultwarden"
before=$(full_snapshots)
full_hook -v "$tmp/partial-vaultwarden:/vaultwarden:ro" >/dev/null 2>&1 && fail "hook succeeded with a failing backup command"
assert_eq "$(full_snapshots)" "$before" "files after an attempt that left a partial snapshot"
echo "PASS failed-attempt-cleanup"

echo "INFO - restore the newest snapshot into a fresh volume"
docker exec "$sq" cp "/data/$newest" /restore/db.sqlite3
assert_eq "$(sql /restore/db.sqlite3 'PRAGMA integrity_check')" ok "integrity of the restored copy"
assert_eq "$(sql /restore/db.sqlite3 'SELECT count(*) FROM drill_rows')" "$expected" "rows in the restored copy"
docker run -d --name "$vw_restore" -v "$restore_vol:/data" "$image" >/dev/null
wait_alive "$vw_restore"
echo "PASS restore"

echo "All Vaultwarden backup checks passed."
