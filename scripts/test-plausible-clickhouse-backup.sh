#!/usr/bin/env bash

# Offline end-to-end test of the plausible-clickhouse Velero pre-backup hook and the restore
# procedure in infrastructure/velero/README.md, run against the pinned image in Docker.
# usage: scripts/test-plausible-clickhouse-backup.sh   (needs docker, kustomize, yq, openssl)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

run_id="chbk-$$"
tmp=$(mktemp -d)
pass=$(openssl rand -hex 16)
bk_vol="$run_id-backups"
data_vol="$run_id-data"
restore_vol="$run_id-restore-data"
containers=("$run_id-main" "$run_id-restore" "$run_id-hookrun" "$run_id-hookstub")

cleanup() {
  docker rm -f "${containers[@]}" >/dev/null 2>&1 || true
  docker volume rm -f "$bk_vol" "$data_vol" "$restore_vol" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

# Extract the committed bytes from the rendered manifests rather than keeping copies.
rendered="$tmp/rendered.yaml"
kustomize build apps/prod/plausible --load-restrictor=LoadRestrictionsNone >"$rendered"
mkdir -p "$tmp/hook"
yq -r 'select(.kind=="ConfigMap" and .metadata.name=="plausible-clickhouse-config") | .data["backup-disk.xml"]' "$rendered" >"$tmp/backup-disk.xml"
yq -r 'select(.kind=="ConfigMap" and .metadata.name=="plausible-clickhouse-backup-hook") | .data["pre-backup.sh"]' "$rendered" >"$tmp/hook/pre-backup.sh"
image=$(yq -r 'select(.kind=="HelmRelease" and .metadata.name=="plausible-clickhouse") | .spec.values.controllers.main.containers.main.image | .repository + ":" + .tag' "$rendered")
[ -s "$tmp/backup-disk.xml" ] && [ -s "$tmp/hook/pre-backup.sh" ] || fail "could not extract hook or disk config"

env_args=(-e CLICKHOUSE_USER=plausible -e "CLICKHOUSE_PASSWORD=$pass" -e CLICKHOUSE_DB=plausible)

pull() {
  docker pull "$image" >/dev/null 2>&1 || { sleep 5; docker pull "$image" >/dev/null; }
}

start_server() { # name data-volume
  docker create --name "$1" "${env_args[@]}" \
    -v "$2:/var/lib/clickhouse" -v "$bk_vol:/var/lib/clickhouse-backups" "$image" >/dev/null
  docker cp "$tmp/backup-disk.xml" "$1:/etc/clickhouse-server/config.d/backup-disk.xml"
  docker cp "$tmp/hook/." "$1:/etc/clickhouse-backup-hook/"
  docker start "$1" >/dev/null
  # The entrypoint runs a throwaway server first; ready means PID 1 is the real server and it answers.
  for _ in $(seq 1 90); do
    if [ "$(docker exec "$1" cat /proc/1/comm 2>/dev/null)" = clickhouse-serv ] && docker exec "$1" clickhouse-client --query 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  docker logs "$1" 2>&1 | tail -20 >&2
  fail "$1 did not become ready"
}

ch() { local c=$1; shift; docker exec "$c" clickhouse-client "$@"; }
chm() { docker exec -i "$1" clickhouse-client --multiquery; }
complete_count() { docker exec "$1" sh -c 'ls -1d /var/lib/clickhouse-backups/*/COMPLETE 2>/dev/null | wc -l' | tr -d ' '; }

echo "INFO - image $image"
pull
main="$run_id-main"
start_server "$main" "$data_vol"

echo "INFO - seeding"
chm "$main" <<SQL
CREATE TABLE plausible.events_v2 (id UInt64, name String) ENGINE = MergeTree ORDER BY id;
INSERT INTO plausible.events_v2 SELECT number, toString(number) FROM numbers(5000);
CREATE TABLE plausible.location_data (type String, id String, name String) ENGINE = MergeTree ORDER BY (type, id);
INSERT INTO plausible.location_data VALUES ('country', 'US', 'United States');
CREATE DICTIONARY plausible.location_data_dict (type String, id String, name String)
  PRIMARY KEY type, id
  SOURCE(CLICKHOUSE(TABLE 'location_data' DB 'plausible' USER 'plausible' PASSWORD '$pass'))
  LIFETIME(0) LAYOUT(COMPLEX_KEY_HASHED());
CREATE FUNCTION acquisition_channel_test AS (a, b) -> concat(a, '/', b);
SQL
ch "$main" --query "SELECT dictGet('plausible.location_data_dict', 'name', ('country','US'))" >/dev/null || fail "dictionary does not work before backup"

# Planted entries the hook must never touch.
docker exec "$main" sh -c 'mkdir -p /var/lib/clickhouse-backups/lost+found /var/lib/clickhouse-backups/keepme'

hook() { docker exec "$main" /bin/sh /etc/clickhouse-backup-hook/pre-backup.sh 2>&1; }

echo "INFO - rotation"
outputs=""
for i in 1 2 3; do
  outputs+="$(hook)"$'\n'
  [ "$i" = 3 ] || sleep 1
done
assert_eq "$(complete_count "$main")" 2 "complete copies after 3 runs"
docker exec "$main" test -d /var/lib/clickhouse-backups/lost+found || fail "lost+found was removed"
docker exec "$main" test -d /var/lib/clickhouse-backups/keepme || fail "non-matching dir was removed"

docker exec "$main" sh -c 'mkdir -p /var/lib/clickhouse-backups/20200101T000000Z/plausible && touch /var/lib/clickhouse-backups/20200101T000000Z/plausible/partial'
sleep 1
outputs+="$(hook)"$'\n'
docker exec "$main" test -e /var/lib/clickhouse-backups/20200101T000000Z && fail "incomplete dir survived rotation"
assert_eq "$(complete_count "$main")" 2 "complete copies after incomplete cleanup"

echo "INFO - credential leak check"
if printf '%s' "$outputs" | grep -qF "$pass"; then fail "password appeared in hook output"; fi

echo "INFO - restore into a fresh data volume"
expected_rows=$(ch "$main" --query 'SELECT count() FROM plausible.events_v2')
restore="$run_id-restore"
start_server "$restore" "$restore_vol"

ts=$(docker exec "$restore" sh -c 'ls -1d /var/lib/clickhouse-backups/*/COMPLETE | sort | tail -1 | cut -d/ -f5')
ch "$restore" --query "DROP DATABASE IF EXISTS plausible SYNC"
ch "$restore" --query "RESTORE DATABASE plausible FROM Disk('backups', '$ts/plausible')" >/dev/null

# Simulate Plausible's migrations having run first: the UDF exists already, with another body.
docker exec "$restore" sh -c 'ls /var/lib/clickhouse-backups/'"$ts"'/user_defined/*.sql >/dev/null' || fail "backup copy has no UDF files"
docker exec "$restore" sh -c 'head -q -n 1 /var/lib/clickhouse-backups/'"$ts"'/user_defined/*.sql' | grep -qE '^[[:space:]]*CREATE[[:space:]]+FUNCTION[[:space:]]' \
  || fail "stored UDF does not start with CREATE FUNCTION; the replay rewrite would be a no-op"
ch "$restore" --query "CREATE FUNCTION acquisition_channel_test AS (a, b) -> concat(a, '-', b)"
assert_eq "$(ch "$restore" --query "SELECT acquisition_channel_test('a','b')")" "a-b" "pre-existing UDF"

# Same loop as README step 4.
replay_out=$(docker exec "$restore" sh -c "ts=$ts; "'for f in /var/lib/clickhouse-backups/$ts/user_defined/*.sql; do
  [ -e "$f" ] || continue
  sed -E '"'"'1s/^[[:space:]]*CREATE[[:space:]]+FUNCTION[[:space:]]/CREATE OR REPLACE FUNCTION /'"'"' "$f" | clickhouse-client --multiquery || echo "UDF replay failed: $f"
done' 2>&1)
case "$replay_out" in *"UDF replay failed"*) fail "UDF replay: $replay_out" ;; esac

assert_eq "$(ch "$restore" --query 'SELECT count() FROM plausible.events_v2')" "$expected_rows" "restored row count"
assert_eq "$(ch "$restore" --query "SELECT acquisition_channel_test('a','b')")" "a/b" "restored UDF"
assert_eq "$(ch "$restore" --query "SELECT dictGet('plausible.location_data_dict', 'name', ('country','US'))")" "United States" "restored dictGet"

echo "INFO - server-down failure keeps existing copies"
docker stop "$main" >/dev/null
hookrun="$run_id-hookrun"
docker create --name "$hookrun" "${env_args[@]}" -v "$bk_vol:/var/lib/clickhouse-backups" \
  --entrypoint /bin/sh "$image" /etc/clickhouse-backup-hook/pre-backup.sh >/dev/null
docker cp "$tmp/hook/." "$hookrun:/etc/clickhouse-backup-hook/"
if docker start -a "$hookrun" >"$tmp/down.out" 2>&1; then fail "hook exited 0 with the server down"; fi
if grep -qF "$pass" "$tmp/down.out"; then fail "password appeared in failure output"; fi
grep -q 'clickhouse backup ' "$tmp/down.out" && grep -qE 'failed: clickhouse-client exit [1-9][0-9]*,' "$tmp/down.out" \
  || fail "no failure diagnostic in server-down output: $(cat "$tmp/down.out")"
assert_eq "$(docker exec "$restore" sh -c 'ls -1d /var/lib/clickhouse-backups/*/COMPLETE | wc -l' | tr -d ' ')" 2 "complete copies after failed run"

echo "INFO - BACKUP returning a non-BACKUP_CREATED status"
hookstub="$run_id-hookstub"
mkdir -p "$tmp/stub"
cat >"$tmp/stub/clickhouse-client" <<'STUB'
#!/bin/sh
printf '%s\tBACKUP_FAILED\n' "$CLICKHOUSE_PASSWORD"
STUB
chmod +x "$tmp/stub/clickhouse-client"
docker create --name "$hookstub" "${env_args[@]}" -v "$bk_vol:/var/lib/clickhouse-backups" \
  -e PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  --entrypoint /bin/sh "$image" /etc/clickhouse-backup-hook/pre-backup.sh >/dev/null
docker cp "$tmp/hook/." "$hookstub:/etc/clickhouse-backup-hook/"
docker cp "$tmp/stub/." "$hookstub:/stub/"
if docker start -a "$hookstub" >"$tmp/stub.out" 2>&1; then fail "hook exited 0 on BACKUP_FAILED"; fi
grep -qF 'exit 0, status BACKUP_FAILED' "$tmp/stub.out" || fail "no status diagnostic: $(sed "s/$pass/<redacted>/g" "$tmp/stub.out")"
if grep -qF "$pass" "$tmp/stub.out"; then fail "password appeared in status-failure output"; fi
assert_eq "$(docker exec "$restore" sh -c 'ls -1d /var/lib/clickhouse-backups/*/COMPLETE | wc -l' | tr -d ' ')" 2 "complete copies after status failure"

echo PASS
