# Blackbox exporter

Anonymous synthetic checks run from inside the cluster. The exporter is in
`apps/base/blackbox-exporter/`; the checks and their alerts are here.
`scripts/test-authentik-login-alert.sh` proves them against a real Authentik.

## Authentik login alert

Five checks run every minute against the public address, with no account. If any one
fails for 10 minutes in a row, `AuthentikLoginBroken` (critical) sends one email through
the `email-default` receiver (Alertmanager, then Gmail SMTP). Nothing on that path uses
Authentik. The email's own text says what failed and the first steps to take, because its
Alertmanager, Source and footer links need an Authentik login.

Expect the email about 12 minutes after most breaks, and up to about 17 for a broken
login flow, because Authentik caches flow plans for 5 minutes. A restart during an
upgrade is quiet: one success resets the 10 minutes. A long migration may pass 10
minutes, and then the alert is true.

### What each check covers

Each check uses `https://`, verifies the certificate and does not follow redirects.

- `login-flow`: `/api/v3/flows/executor/authentication-flow/` returns 200 and the
  identification stage, so Authentik built the first login step.
- `login-page`: `/if/flow/authentication-flow/` returns 200 and the `ak-flow-executor`
  element, the page a person opens.
- `oidc-discovery`: Grafana's `.well-known/openid-configuration` returns 200 and an
  authorize address.
- `oidc-authorize`: Grafana's authorize request returns 302 to the login flow. A broken
  provider also returns 302, but back to Grafana with an error, so the `Location` is read.
- `forward-auth`: `https://prometheus.<domain>/` returns 302 to Authentik's authorize
  page, which covers Traefik's login gate and the built-in outpost.

Caught: database down, a flow or schema broken by a migration, a broken Grafana
provider, an expired or wrong certificate, Traefik or cluster DNS down, the built-in
outpost down.

Missed: anything after the first page (password, passkey or MFA, the token exchange, one
other app's provider); scripts or styles failing in the browser; the NAS outpost, which
fails separately; the whole node, Prometheus or outbound mail being down, because the
monitor shares the node; problems between the internet and the node, because the checks
start inside the cluster.

The checks add a few thousand anonymous session rows a day to Authentik; each expires
after a day.

`AuthentikLoginCheckMissing` (warning) fires when any of the five results is absent for
15 minutes: a deleted `Probe`, one Prometheus no longer selects, or a dead exporter.

### When no update is to blame

- Database: `kubectl -n default get pods | grep authentik-postgresql`, and its logs.
- Certificate: open the login page in a private window and read the warning; Traefik
  renews it, see `kubectl -n kube-system logs ds/traefik --since=1h | grep -i acme`.
- Traefik: `kubectl -n kube-system get pods -l k8s-app=traefik-ingress-lb`.

### After a revert

The same patch is not merged again, but the next one installs itself and may bring the
break back. Until the cause is known, add a separate rule to `.github/renovate.json` with
`matchPackageNames: ["authentik"]` and `allowedVersions`, and no `matchUpdateTypes`:
Renovate rejects the two together, and a rejected config stops it for the whole repo.

Until the change that makes the server image follow the chart version has merged, prod
pins the image in `apps/prod/authentik/authentik.hr.yaml`. A chart-only update then
leaves the image, and so the database, alone: reverting it is enough and no restore
applies.

### Restore a dump from before the update

Only when the update changed the database: the revert is live and login is still
broken. Dump names carry UTC times (`authentik-YYYYMMDD-HHMMSS.dump`), so convert the
update's merge time to UTC before choosing. Changes made since the chosen dump are lost,
and dumps are kept for about a week. The helper pod stops after an hour, so run the steps
in one sitting.

1. Confirm the revert is live. Both deployments must name the older image and the
   HelmRelease must not be in progress. An older pod that is not ready is fine, because
   it may be failing on the newer data.

   ```sh
   kubectl -n default get deploy authentik-server authentik-worker -o wide
   kubectl -n default get helmrelease authentik
   ```

   If an image is still the newer one, stop. Check that the revert PR merged, then read
   the messages on the `authentik` HelmRelease and the `prod-apps` Kustomization and fix
   that first. Restoring now would let the newer version change the old data again.

2. Start the helper pod, pick the newest dump older than the update, check it and copy
   it to the pod's `/tmp` (the pod takes the copy with it when it stops).

   ```sh
   kubectl apply -f infrastructure/backup/cnpg-restore.pod.yaml
   kubectl -n default wait pod/cnpg-restore --for=condition=Ready --timeout=2m
   kubectl -n default exec cnpg-restore -- ls /backups/authentik
   dump=authentik-YYYYMMDD-HHMMSS.dump
   kubectl -n default exec cnpg-restore -- sh -c "pg_restore -l /backups/authentik/$dump >/dev/null && cp /backups/authentik/$dump /tmp/authentik-restore.dump"
   ```

3. Only then keep the current state with the manual backup. Its cleanup also deletes old
   dumps, possibly the one just copied.

   ```sh
   kubectl -n default create job --from=cronjob/cnpg-pg-dump-backup cnpg-backup-manual
   kubectl -n default wait --for=condition=complete job/cnpg-backup-manual --timeout=10m
   kubectl -n default delete job cnpg-backup-manual
   ```

4. Check the images once more with the two commands from step 1, then stop Authentik and
   wait for its pods to go.

   ```sh
   kubectl -n default scale deploy/authentik-server deploy/authentik-worker --replicas=0
   kubectl -n default wait --for=delete pod -l app.kubernetes.io/name=authentik --timeout=2m
   ```

5. In the helper pod (`kubectl -n default exec -it cnpg-restore -- sh`), turn the copy
   into an SQL file, then in one transaction as the `authentik` owner drop every schema,
   create an empty `public` and load the file. A damaged dump stops before the database
   is touched, and a failed load rolls back.

   ```sh authentik-restore
   set -eu
   host=authentik-postgresql-cnpg-cluster-rw
   export PGPASSWORD=$(cat /secrets/authentik/password)
   dump=/tmp/authentik-restore.dump

   pg_restore -l "$dump" | grep -vE '^[0-9]+; [0-9]+ [0-9]+ (EXTENSION|COMMENT - EXTENSION) ' >/tmp/restore.list
   pg_restore -l "$dump" | awk '$4 == "EXTENSION" { print $6 }' >/tmp/extensions
   pg_restore -f /tmp/restore.sql --no-owner --no-privileges -L /tmp/restore.list "$dump"

   cat >/tmp/reset.sql <<'SQL'
   DO $$
   DECLARE s text;
   BEGIN
     FOR s IN SELECT nspname FROM pg_namespace WHERE nspname NOT LIKE 'pg\_%' AND nspname <> 'information_schema' LOOP
       EXECUTE format('DROP SCHEMA %I CASCADE', s);
     END LOOP;
   END $$;
   CREATE SCHEMA public AUTHORIZATION pg_database_owner;
   SQL
   while read -r ext; do echo "CREATE EXTENSION IF NOT EXISTS \"$ext\";"; done </tmp/extensions >>/tmp/reset.sql

   psql -h "$host" -U authentik -d authentik -v ON_ERROR_STOP=1 --single-transaction -f /tmp/reset.sql -f /tmp/restore.sql
   ```

6. Leave the pod, delete it, start Authentik again and open the login page.

   ```sh
   kubectl -n default delete pod cnpg-restore
   kubectl -n default scale deploy/authentik-server deploy/authentik-worker --replicas=1
   kubectl -n default rollout status deploy/authentik-server --timeout=5m
   ```

   If the `authentik` HelmRelease still shows a failed upgrade from the broken period,
   run `flux reconcile helmrelease authentik -n default --force`: the release has no
   retries left, so a plain reconcile leaves it failed.

The existing restore snippet in `infrastructure/backup/README.md` is not used here: it
drops only what the dump contains, so it fails when an update added a table linked to an
old one. Emptying only `public` is not enough either, because Authentik also has a
`template` schema.
