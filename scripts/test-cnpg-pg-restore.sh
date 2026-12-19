#!/usr/bin/env bash

# Offline test of the owner-role pg_restore procedure in infrastructure/backup/README.md for plausible and authentik, run in Docker.
# usage: scripts/test-cnpg-pg-restore.sh   (needs docker, yq, openssl)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

run_id="cnpgrs-$$"
tmp=$(mktemp -d)
net="$run_id-net"
srv="$run_id-pg"
bk_vol="$run_id-backups"
pass=$(openssl rand -hex 16)

cleanup() {
  docker rm -f "$srv" >/dev/null 2>&1 || true
  docker volume rm -f "$bk_vol" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

image=$(yq -r '.spec.jobTemplate.spec.template.spec.containers[0].image' infrastructure/backup/cnpg-backup.cronjob.yaml)
pod_image=$(yq -r '.spec.containers[0].image' infrastructure/backup/cnpg-restore.pod.yaml)
assert_eq "$pod_image" "$image" "restore pod image tracks the CronJob"

# Run the README's snippet verbatim.
awk '/^```sh restore-snippet$/ { on = 1; next } /^```$/ { on = 0 } on' infrastructure/backup/README.md >"$tmp/restore.sh"
[ -s "$tmp/restore.sh" ] || fail "no restore-snippet block in infrastructure/backup/README.md"

for a in plausible authentik; do
  mkdir -p "$tmp/secrets/$a"
  printf '%s' "$pass" >"$tmp/secrets/$a/password"
  chmod 755 "$tmp/secrets/$a"
  chmod 644 "$tmp/secrets/$a/password"
done
chmod 755 "$tmp/secrets"

# The app under test; use_app sets what the helpers below read.
app=
host=
use_app() { app=$1; host=$1-postgresql-cnpg-cluster-rw; }

# client <docker-run-args> -- <cmd...>: a postgres client container on the test network.
client() {
  docker run --rm --network "$net" -v "$tmp/secrets:/secrets:ro" "$@"
}
psql_super() { docker exec -i "$srv" psql -U postgres -v ON_ERROR_STOP=1 "$@"; }
psql_owner() {
  client -i -v "$bk_vol:/backups:ro" "$image" \
    sh -c 'PGPASSWORD=$(cat /secrets/'"$app"'/password) psql -h '"$host"' -U '"$app"' -d '"$app"' -v ON_ERROR_STOP=1 -At "$@"' sh "$@"
}
restore() {
  client --user 70 -e app="$app" -v "$bk_vol:/backups:ro" -v "$tmp/restore.sh:/restore.sh:ro" "$image" sh /restore.sh
}

echo "INFO - image $image"
docker pull "$image" >/dev/null 2>&1 || { sleep 5; docker pull "$image" >/dev/null; }
docker network create "$net" >/dev/null
docker volume create "$bk_vol" >/dev/null

docker run -d --name "$srv" --network "$net" \
  --network-alias plausible-postgresql-cnpg-cluster-rw --network-alias authentik-postgresql-cnpg-cluster-rw \
  -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" "$image" >/dev/null
for _ in $(seq 1 60); do
  # The entrypoint's throwaway server has no TCP listener, so TCP readiness means the real one is up.
  docker exec "$srv" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$srv" pg_isready -h 127.0.0.1 -U postgres >/dev/null || fail "postgres did not become ready"

# Same shape as production: the owner role owns the database (plausible's citext is owned by postgres).
recreate_db() {
  psql_super -d postgres <<SQL >/dev/null
DROP DATABASE IF EXISTS $app WITH (FORCE);
CREATE DATABASE $app OWNER $app;
SQL
}
count() { psql_owner -c "SELECT count(*) FROM $table" | tr -d '[:space:]'; }
citext_present() { psql_owner -c "SELECT count(*) FROM pg_extension WHERE extname = 'citext'" | tr -d '[:space:]'; }
check_restored() {
  assert_eq "$(count)" "$expected" "$app $1 row count"
  if [ "$app" = plausible ]; then
    assert_eq "$(psql_owner -c "SELECT count(*) FROM users WHERE email = 'ALICE@example.com'" | tr -d '[:space:]')" 1 "$1 citext comparison"
    assert_eq "$(citext_present)" 1 "$1 citext present"
  fi
}

# seed_app: creates the role, database and rows; sets $table and $expected.
seed_app() {
  psql_super -d postgres >/dev/null <<SQL
CREATE ROLE $app LOGIN PASSWORD '$pass';
SQL
  recreate_db
  if [ "$app" = plausible ]; then
    psql_super -d plausible -c 'CREATE EXTENSION citext' >/dev/null
    psql_owner >/dev/null <<'SQL'
CREATE TABLE users (id serial PRIMARY KEY, email citext NOT NULL UNIQUE);
INSERT INTO users (email) SELECT 'user' || n || '@example.com' FROM generate_series(1, 50) n;
INSERT INTO users (email) VALUES ('Alice@Example.com');
SQL
    table=users
    expected=51
  else
    psql_owner >/dev/null <<'SQL'
CREATE TABLE authentik_core_user (id serial PRIMARY KEY, username text NOT NULL UNIQUE);
INSERT INTO authentik_core_user (username) SELECT 'user' || n FROM generate_series(1, 40) n;
SQL
    table=authentik_core_user
    expected=40
  fi
}

# Dump exactly as the CronJob does, then add a newer rollback file the glob must skip.
dump_app() {
  client --user 0 -v "$bk_vol:/backups" "$image" sh -c '
    set -e
    mkdir -p /backups/'"$app"'
    PGPASSWORD=$(cat /secrets/'"$app"'/password) pg_dump -h '"$host"' -U '"$app"' -d '"$app"' -Fc -f /backups/'"$app"'/'"$app"'-20260101-000000.dump
    sleep 1
    echo not-an-archive >/backups/'"$app"'/pre-pg18-'"$app"'-20260101-000000.dump
  '
}

extra_row() {
  if [ "$app" = plausible ]; then
    psql_owner -c "INSERT INTO users (email) VALUES ('extra@example.com')" >/dev/null
  else
    psql_owner -c "INSERT INTO authentik_core_user (username) VALUES ('extra')" >/dev/null
  fi
}

echo "INFO - plausible"
use_app plausible
seed_app
dump_app

echo "INFO - guard: the unfiltered command fails in place"
extra_row
set +e
out=$(client --user 70 -v "$bk_vol:/backups:ro" "$image" sh -c '
  PGPASSWORD=$(cat /secrets/plausible/password) pg_restore -h '"$host"' -U plausible -d plausible \
    -c --if-exists --exit-on-error --single-transaction /backups/plausible/plausible-20260101-000000.dump' 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "unfiltered in-place restore unexpectedly succeeded"
case "$out" in *"must be owner of extension"*) ;; *) fail "unfiltered restore failed for another reason: $out" ;; esac
assert_eq "$(count)" "$((expected + 1))" "failed restore rolled back"
echo "PASS unfiltered-guard"

# in_place, fresh_database and file_password run for whichever app is selected.
in_place() {
  echo "INFO - scenario (a): in place, rows added after the dump"
  restore >/dev/null || fail "$app in-place restore exited non-zero"
  check_restored "in-place"
  echo "PASS in-place"
}
fresh_database() {
  echo "INFO - scenario (b): fresh database, no extensions"
  recreate_db
  assert_eq "$(citext_present)" 0 "fresh $app db has no citext"
  restore >/dev/null || fail "$app fresh-database restore exited non-zero"
  check_restored "fresh-database"
  echo "PASS fresh-database"
}
file_password() {
  echo "INFO - scenario (c): password only from the mounted file"
  recreate_db
  cid=$(docker create --network "$net" --user 70 -e app="$app" -v "$tmp/secrets:/secrets:ro" -v "$bk_vol:/backups:ro" -v "$tmp/restore.sh:/restore.sh:ro" "$image" sh /restore.sh)
  trap 'docker rm -f "$cid" >/dev/null 2>&1 || true; cleanup' EXIT
  inspect=$(docker inspect --format '{{json .Config.Env}} {{json .Config.Cmd}} {{json .Config.Entrypoint}}' "$cid")
  case "$inspect" in *"$pass"*) fail "password present in the container's env or argv" ;; esac
  docker start -a "$cid" >/dev/null || fail "$app file-password restore exited non-zero"
  docker rm -f "$cid" >/dev/null
  trap cleanup EXIT
  check_restored "file-password"
  echo "PASS file-password"
}

in_place
fresh_database
file_password
echo "PASS plausible"

echo "INFO - authentik"
use_app authentik
seed_app
dump_app
extra_row
in_place
fresh_database
file_password
echo "PASS authentik"

echo "All CNPG pg_restore checks passed."
