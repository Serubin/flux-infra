# Velero (Kopia node agent)

Velero backs up workload data with **filesystem backups** (Kopia uploader) to **Backblaze B2** using the AWS S3-compatible API. This replaces Longhorn’s native S3 backup path and uses a separate prefix in the same bucket (`velero-backups/`).

## Layout

| Path | Purpose |
|------|---------|
| [namespace.yaml](namespace.yaml) | `velero` namespace |
| [velero.hr.yaml](velero.hr.yaml) | HelmRelease (controller, node agent, BSL, AWS plugin, and `Schedule` CRs via chart `values.schedules`) |
| [metrics.servicemonitor.yaml](metrics.servicemonitor.yaml) | ServiceMonitor scraping the controller's `http-monitoring` port (:8085) |
| [backup-status.rules.yaml](backup-status.rules.yaml) | Alerts for failed scheduled backups; tests in [backup-status.rules.test.yaml](backup-status.rules.test.yaml) |
| [maintenance.rules.yaml](maintenance.rules.yaml) | Alert for stale repo maintenance |

## Cluster secrets (Flux `postBuild`)

Edit prod cluster secrets with SOPS and set:

- `VELERO_B2_BUCKET` — bucket name (same bucket as former Longhorn target is fine)
- `VELERO_B2_ENDPOINT` — e.g. `https://s3.us-west-004.backblazeb2.com`

Remove obsolete keys when ready:

- `LONGHORN_BACKUP_TARGET` (no longer used)

## B2 credentials secret

`configs/prod/velero-b2-credentials.sops.yaml` defines Secret `velero-b2-credentials` in namespace `velero`, key `cloud`, INI format:

```ini
[default]
aws_access_key_id = <B2 application key ID>
aws_secret_access_key = <B2 application key>
```

Create or update with `sops configs/prod/velero-b2-credentials.sops.yaml`, then `sops -e -i` before commit.

## Schedules

Defined under `values.schedules` in the HelmRelease. The chart names resources `{release}-{key}` (release `velero` → `velero-hourly-backup`, `velero-daily-backup`, `velero-weekly-backup`).

| Values key | Cron | TTL |
|------------|------|-----|
| `hourly-backup` | `0 * * * *` | 12h |
| `daily-backup` | `0 2 * * *` | 7d (`168h`) |
| `weekly-backup` | `0 3 * * 0` | 10 weeks (`1680h`) |

All use `defaultVolumesToFsBackup: true`. Local-path and explicitly excluded volumes are opted out via `backup.velero.io/backup-volumes-excludes` on pods.

All three also reference the `velero-resource-policies` ConfigMap (chart `values.configMaps.resource-policies`), whose volume policy skips every `emptyDir`. Those volumes are scratch space wiped on each pod restart; backing them up added ~2 minutes per volume and caused `PartiallyFailed` runs when short-lived pods (e.g. kopia maintenance jobs) exited mid-backup.

The policies also skip CNPG data volumes (`cnpg.io/pvcRole: PG_DATA`) in every schedule. Velero copies files one by one while Postgres is running, so the copy is not a consistent point-in-time image, and these volumes produced over half the repo's daily churn. Databases are restored from the pg_dump volume (`cnpg-backups-pvc`, see `infrastructure/backup/`), which is still backed up.

Prometheus (`app.kubernetes.io/name: prometheus`) is skipped by the hourly and daily schedules and kept only in the weekly one, which uses `velero-resource-policies-weekly`. TSDB compaction rewrites several GB of blocks a day, so hourly copies were mostly churn. Restoring from an hourly or daily backup brings Prometheus back empty; restore it from the latest weekly backup instead if its history matters.

## Alerts

Ad-hoc backups (`schedule=""`) are ignored. The `velero_backup_last_status` gauge is not used: the controller resets it to 1 every minute.

- `VeleroBackupFailed` (warning), daily, weekly and any other schedule: a scheduled backup ended `PartiallyFailed`, `Failed` or `FailedValidation` in the last 15 minutes, from the failure counters. It fires on the first failure and resolves on its own.
- `VeleroBackupFailed` (warning), hourly: two runs in a row ended `PartiallyFailed`, `Failed` or `FailedValidation`, in any mix. Runs finish about :11, so a 90 minute window holds two consecutive runs but not the one before them; one failure between successes sends nothing. The email goes out about two minutes after the second run ends (30s scrape, rule evaluation, 30s Alertmanager `group_wait`). It resolves when the first failure leaves the window, 30 minutes later, and a third failure in a row alerts again. A counter series that starts at 1, as after a Velero restart, counts as one failure.
- `VeleroBackupStale` (warning): daily and weekly only, no successful backup for one period plus 30 minutes (daily 24h30m, weekly 7d30m). It stays until a run succeeds. Hourly has no warning, because one failed run already leaves two hours between successes.
- `VeleroBackupStale` (critical): no successful backup for two periods plus 30 minutes (hourly 2h30m, daily 48h30m, weekly 14d30m), or no `velero_backup_last_successful_timestamp` at all for one of the three schedules. For hourly this is the alert for a schedule that stopped running, about 35 minutes after a second failure. Schedules not named in the rules get `VeleroBackupFailed` only.
- `VeleroMetricsMissing` fires when `velero_backup_attempt_total` for the hourly schedule is absent for 30 minutes, for example if the ServiceMonitor stops matching. `VeleroBackupFailed` cannot fire without Velero's counters; `VeleroBackupStale` still goes critical through its `absent()` branches once the success timestamps are absent too.

The success timestamp is rebuilt every minute from retained `Completed` backups, so it survives a restart until they expire (hourly 12h, daily 7d, weekly 10w).

Find the cause:

```bash
velero backup get | grep -v Completed
velero backup describe <backup> --details
velero backup logs <backup>
```

Run the rule tests with the extracted spec next to the test file, as for Longhorn's `disk-space.rules.test.yaml`:

```bash
d=$(mktemp -d); yq e '.spec' infrastructure/velero/backup-status.rules.yaml > "$d/backup-status.rules.yaml"
cp infrastructure/velero/backup-status.rules.test.yaml "$d/"
docker run --rm -v "$d:/w" -w /w --entrypoint promtool prom/prometheus:v3.16.0 test rules backup-status.rules.test.yaml
```

## Plausible ClickHouse

The live ClickHouse data volume (`plausible-clickhouse-data-pvc`) is excluded from every schedule. ClickHouse merges and deletes parts while kopia walks the directory, which cancelled PVBs (`readdirent ...: no such file or directory`) and left whole backups `PartiallyFailed`. Even the copies that finished were not point-in-time consistent.

Instead, a pre-backup hook on the pod (`apps/base/plausible/clickhouse-backup-hook.configmap.yaml`, wired by `pre.hook.backup.velero.io/*` annotations in `clickhouse.hr.yaml`) runs ClickHouse's own `BACKUP DATABASE plausible TO Disk('backups', '<ts>/plausible')` onto a separate PVC, `plausible-clickhouse-backups-pvc` (mounted at `/var/lib/clickhouse-backups`), which Velero backs up normally. The hook also copies the SQL UDFs from `/var/lib/clickhouse/user_defined` (they live outside any database, so `BACKUP DATABASE` misses them) and writes a `COMPLETE` marker last. It keeps the two newest complete copies and deletes everything else matching the timestamp pattern; other entries such as `lost+found` are never touched. Two are kept so a second backup starting right after the first cannot delete the copy the first is still uploading. That pruning runs both before the dump and after it, so a full volume heals on the run that finds it, and a failed run still leaves stale and partial copies cleared. The hook uses the container's `CLICKHOUSE_USER`/`CLICKHOUSE_PASSWORD` env, so no credential appears in git, annotations or argv. `on-error: Fail` turns a failed dump into a `PartiallyFailed` backup rather than a silently stale one. The ConfigMap carries `kustomize.toolkit.fluxcd.io/substitute: disabled` because `prod-apps` substitutes `${...}`, which silently rewrote the script's shell expansions (`${root:?}`, `${status:-unknown}`); `scripts/check-plausible-clickhouse-hook-render.sh` fails if that opt-out is dropped.

`BACKUP` snapshots each table's active parts, but not all tables atomically: inserts landing during the ~1s dump can skew `events_v2` against `sessions_v2` by that window.

**Not in the backup:** the `system` log tables (diagnostic only; they come back empty) and the old `plausible-clickhouse-pvc` (local-path) volume.

**Disk space:** at most three copies exist at once (two kept plus the one being written), about 12 MiB today (the `plausible` database is ~3.8 MiB). The 2Gi PVC is thin-provisioned. The live data volume is unchanged. Each Velero backup uploads a ~4 MiB directory instead of the 1.5 GiB live volume.

**Check a backup:**

```bash
velero backup describe <backup> --details   # expect a PVB for `backups`, none for `data`
velero backup logs <backup> | grep -i hook
kubectl -n default exec deploy/plausible-clickhouse -c main -- ls /var/lib/clickhouse-backups
```

**Rollout:** merging changes the pod spec, so the Deployment recreates and ClickHouse is briefly unavailable. Reconcile at :45-:55, clear of the :00 backups.

### Restore

Velero restores the `backups` PVC contents. The `data` volume is not backed up, and the `longhorn` class uses `Retain`, so Velero restores the PVC and PV objects as-is instead of provisioning a new volume. They point at a Longhorn volume that may no longer exist (DR) or at the stale pre-restore data (in-place), so step 2 replaces them with a fresh empty one.

1. Stop Plausible from running migrations against the empty ClickHouse:

   ```bash
   flux suspend hr plausible -n default
   kubectl -n default scale deploy/plausible --replicas=0
   ```

   Do not use `--exclude-resources ...,pods` to keep Velero from starting the restored Plausible pod. Velero restores file-system-backup volume data (the `backups` PVC contents included) through the restored pods, so excluding `pods` restores every such volume empty. Excluding only `deployments.apps,replicasets.apps` still restores the pods themselves. Rely on the suspend and scale-down above; step 4 is safe whether or not migrations ran first.

2. Replace the restored `data` claim with a fresh empty one. Suspend the ClickHouse HelmRelease so Flux does not scale it back up mid-restore, name the PV, scale ClickHouse down so the claim can be deleted, then let Flux recreate the claim (a kustomize object, so it returns even with the HelmRelease suspended):

   ```bash
   flux suspend hr plausible-clickhouse -n default
   pv=$(kubectl -n default get pvc plausible-clickhouse-data-pvc -o jsonpath='{.spec.volumeName}')
   kubectl -n default scale deploy/plausible-clickhouse --replicas=0
   kubectl -n default delete pvc plausible-clickhouse-data-pvc
   kubectl delete pv "$pv"
   flux reconcile kustomization prod-apps -n flux-system --with-source
   kubectl -n default scale deploy/plausible-clickhouse --replicas=1
   kubectl -n default rollout status deploy/plausible-clickhouse
   ```

   If `$pv` is empty, find it with `kubectl get pv | grep plausible-clickhouse-data-pvc`. In an in-place restore the old Longhorn volume survives the PV delete (`Retain`); remove it in Longhorn once the restore is verified.

3. When `plausible-clickhouse` is Ready, open a shell in it and pick the newest complete copy:

   ```bash
   kubectl -n default exec -it deploy/plausible-clickhouse -c main -- sh
   ts=$(ls -1d /var/lib/clickhouse-backups/*/COMPLETE | sort | tail -1 | cut -d/ -f5)
   ```

4. Restore the database, then the UDFs (the entrypoint created an empty `plausible` database, so drop it first). Plausible's migrations may have created the UDFs already, so the replay rewrites `CREATE FUNCTION` to `CREATE OR REPLACE FUNCTION` and the backup's definition wins:

   ```bash
   clickhouse-client --query "DROP DATABASE IF EXISTS plausible SYNC"
   clickhouse-client --query "RESTORE DATABASE plausible FROM Disk('backups', '$ts/plausible')"
   for f in /var/lib/clickhouse-backups/$ts/user_defined/*.sql; do
     [ -e "$f" ] || continue
     sed -E '1s/^[[:space:]]*CREATE[[:space:]]+FUNCTION[[:space:]]/CREATE OR REPLACE FUNCTION /' "$f" | clickhouse-client --multiquery || echo "UDF replay failed: $f"
   done
   ```

5. Check the data, then resume Flux for both releases:

   ```bash
   clickhouse-client --query "SELECT count() FROM plausible.events_v2"
   clickhouse-client --query "SELECT count() FROM plausible.sessions_v2"
   clickhouse-client --query "SELECT dictGet('plausible.location_data_dict', 'name', ('country','US'))"
   exit
   flux resume hr plausible-clickhouse -n default
   flux resume hr plausible -n default
   ```

6. The restored dictionaries carry the ClickHouse password current at backup time. If `clickhouse-password` was rotated since, recreate each dictionary with `CREATE OR REPLACE DICTIONARY`, taking the password from `$CLICKHOUSE_PASSWORD` inside the pod and never echoing it. Plausible's migrations will not do this.

`scripts/test-plausible-clickhouse-backup.sh` runs steps 3-5 and the hook itself against the pinned image in Docker.

## Vaultwarden

A live SQLite database (`db.sqlite3` plus its WAL) copied file by file is not a consistent image. A pre-backup hook on the pod (`apps/base/vaultwarden/vaultwarden-backup-hook.configmap.yaml`, wired by `pre.hook.backup.velero.io/*` annotations in `vaultwarden.hr.yaml`) runs the image's own `/vaultwarden backup`, which writes `db_<timestamp>.sqlite3` into `/data` with `VACUUM INTO`. The hook keeps the two newest non-empty snapshots and prunes only names that command produces, so `db.sqlite3` and the keys are never touched. A failed attempt's file is removed, and runs take a lock so that one run never removes another's. Two are kept so a second backup starting right after the first cannot delete the copy the first is still uploading. Snapshot names have one-second resolution and the command refuses to overwrite one, so the hook retries after a pause when the 02:00 hourly and daily schedules fire together. Velero still copies `/data` file by file afterwards, so the live files remain in the backup next to the snapshots.

`on-error` is `Continue`. In Velero 1.18.5 (`pkg/backup/backup.go`, `handleItemBlockPreHooks`) a pod whose pre-hook fails with `Fail` is marked backed up and skipped, volume copy included, so `Fail` would turn a failed snapshot into no backup at all. With `Continue` the failure is logged (`kubectl -n velero exec deploy/velero -c velero -- /velero backup logs <backup> | grep -i hook`) and the file copy still runs.

The ConfigMap carries `kustomize.toolkit.fluxcd.io/substitute: disabled` for the same reason as the ClickHouse hook, and its mount is `optional: true` so a restored pod without ConfigMaps can still start its init containers. `scripts/test-vaultwarden-backup.sh` runs the hook against the pinned image in Docker.

**Rollout:** merging adds pod annotations, so Vaultwarden restarts once. Reconcile at :45-:55, clear of the :00 backups.

### Restore drill

Run the drill to prove a restore works before relying on one. It restores the newest backup into a scratch namespace and reads the snapshot with SQLite, without touching the live vault. Work from this repository's root. The `velero` commands run inside the server pod, so no local CLI is needed.

Velero restores file-system volume data only through a restored pod, and the `longhorn` class uses `Retain`, so the scratch volume must be removed the same day: it is a full copy of the vault.

1. Pick the newest completed backup that has a volume backup for the `vaultwarden-data` volume:

   ```bash
   kubectl -n velero exec deploy/velero -c velero -- /velero backup get -n velero
   backup=<newest completed velero-hourly-backup-...>
   kubectl -n velero exec deploy/velero -c velero -- /velero backup describe "$backup" -n velero --details | grep -B1 -A4 -i vaultwarden
   ```

2. Create the scratch namespace (labelled `baseline`, deny-all policy) and the empty `vaultwarden-svc` ServiceAccount. Without the account the API server rejects the restored pod, and the volume is never restored:

   ```bash
   kubectl apply -k infrastructure/velero/restore-drills/vaultwarden
   ```

3. Restore only the pod, claim and volume. Nothing restores an Ingress, ConfigMap or Secret, so the Vaultwarden container is expected not to start (`CreateContainerConfigError`); the restore helper init container still runs and fills the volume. For a pod volume backup Velero provisions a fresh volume instead of reusing the live one:

   ```bash
   kubectl -n velero exec deploy/velero -c velero -- /velero restore create vaultwarden-drill -n velero --from-backup "$backup" \
     --include-namespaces default --namespace-mappings default:vaultwarden-restore-drill \
     --include-resources pods,persistentvolumeclaims,persistentvolumes \
     --selector app.kubernetes.io/name=vaultwarden
   ```

4. Wait for the restored claim to get a volume, then mark the scratch pod, claim and volume so the next hourly backup skips them:

   ```bash
   until [ -n "$(kubectl -n vaultwarden-restore-drill get pvc vaultwarden-data-vaultwarden-0 -o jsonpath='{.spec.volumeName}' 2>/dev/null)" ]; do sleep 2; done
   bash scripts/vaultwarden-restore-drill.sh label vaultwarden-restore-drill
   ```

   The script prints the restored and live volume names, and changes nothing unless it can prove they differ. If it says `REFUSED`, stop the drill. If it says `FAILED`, the pod, claim or volume is not yet excluded from backups: run it again before going on.

5. Wait for the volume data to arrive. The restore itself may report `PartiallyFailed` or `Completed` depending on how it treats the pod; the PodVolumeRestore is what matters:

   ```bash
   kubectl -n velero get podvolumerestores -l velero.io/restore-name=vaultwarden-drill
   ```

   Continue when its phase is `Completed`.

6. Check the newest snapshot from a separate pod that has SQLite. It prints the integrity check and row counts only, and mounts the claim read-only on the restored pod's node:

   ```bash
   kubectl apply -f infrastructure/velero/restore-drills/vaultwarden-sqlite-check.pod.yaml
   kubectl -n vaultwarden-restore-drill wait pod/sqlite-check --for=jsonpath='{.status.phase}'=Succeeded --timeout=3m
   kubectl -n vaultwarden-restore-drill logs sqlite-check
   ```

   Expect `integrity_check ok` and row counts (`users`, `ciphers`, ...) close to the live vault's. The snapshot name carries its UTC time, which must match the backup's `Started` time: the hook is `on-error: Continue`, so an older name means that run's snapshot failed. If the wait times out, the logs say why.

7. Clean up the same day. This deletes the namespace (pod, claim), the retained PV and its Longhorn volume, and checks that all three are gone:

   ```bash
   bash scripts/vaultwarden-restore-drill.sh cleanup vaultwarden-restore-drill
   ```

   It deletes nothing unless the restored volume is provably not the live one. If it stops part-way, it names what to check and remove by hand. The Velero `Restore` record can stay.

## Verification

```bash
kubectl get pods -n velero
velero backup-location get
velero backup create test-backup --wait
velero backup describe test-backup
```

## Restore

Follow [Velero restore documentation](https://velero.io/docs/latest/restore-reference/). FS backups restore pod volume data via the node agent workflow for the target workload.

Volumes on the `Retain` `longhorn` class that Velero does not back up come back as PV objects with no data behind them. See [Plausible ClickHouse](#plausible-clickhouse) for that volume, and below for the CNPG databases. The databases themselves are restored from the dumps; see [infrastructure/backup/README.md](../backup/README.md#restore-a-database).

### CNPG databases

Velero skips CNPG `PG_DATA` volumes (see Schedules), so after a restore each cluster's data claim is a restored PV object with no data behind it. The `longhorn` class is `Retain`: for a volume it has no backup of, Velero 1.18.5 re-provisions only when the PV's reclaim policy is `Delete`, and otherwise [restores the PV as-is](https://github.com/vmware-tanzu/velero/blob/v1.18.5/pkg/restore/restore.go#L1544-L1559) ([`handleSkippedPVHasRetainPolicy`](https://github.com/vmware-tanzu/velero/blob/v1.18.5/pkg/restore/restore.go#L3035-L3048)), pre-bound by name to `default/<cluster>-1` and pointing at its old Longhorn volume. After DR that volume does not exist, so the pod never attaches it. Deleting only the claim is not enough: a claim recreated under the same name re-binds to the dead PV. CNPG cannot take over the restored objects either. It adopts pods and PVCs only through a controller ownerReference ([`IsOwnedByCluster`](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.30.2/internal/controller/cluster_controller.go)), Velero strips ownerReferences, and the restored `Cluster` has no status, so the operator re-runs initdb and reuses the orphaned `<cluster>-1` claim.

Applies to `authentik`, `kutt`, `nocodb` and `plausible`; the cluster is `<app>-postgresql-cnpg-cluster` and the HelmRelease `<app>-postgresql-cnpg`. Dumps live in `cnpg-backups-pvc`, which Velero restores like any other volume.

**Which case are you in?** For each cluster, look at the PV behind its claim:

```bash
c=<app>-postgresql-cnpg-cluster
pv=$(kubectl -n default get pvc $c-1 -o jsonpath='{.spec.volumeName}')
kubectl get pv "$pv" -L velero.io/restore-name
```

- Label empty, in-place restore (the cluster existed before the restore): Velero skipped the existing objects and the data is intact. Do the stale-PV cleanup below, and the pg_restore from [infrastructure/backup/README.md](../backup/README.md#restore-a-database) only if the data itself needs replacing.
- Label empty, fresh-cluster DR where Flux reconciled the app before Velero ran: the cluster is healthy but CNPG just ran initdb, so the database is empty. No reset is needed; the pg_restore is required before the app is resumed.
- Label set: the claim is on a restored PV with no data. Reset the cluster as below.

**Reset a cluster**, per app, in order:

```bash
app=<app>; c=$app-postgresql-cnpg-cluster; hr=$app-postgresql-cnpg

# 1. Stop the app, then the HelmRelease that would recreate the cluster's pods.
flux suspend hr $app -n default
kubectl -n default scale deploy/$app --replicas=0        # authentik: deploy/authentik-server and deploy/authentik-worker
flux suspend hr $hr -n default

# 2. Delete the Cluster and the orphaned restored pods and jobs, which block deleting their claim.
kubectl -n default delete cluster.postgresql.cnpg.io $c --wait
kubectl -n default delete pod,job -l cnpg.io/cluster=$c

# 3. Name the restored PVs bound to this cluster's claims, delete the claims, then the PVs.
pvs=$(kubectl get pv -l velero.io/restore-name -o json \
  | jq -r --arg p "default/$c-" '.items[] | select(.spec.claimRef | (.namespace + "/" + .name) | startswith($p)) | .metadata.name')
kubectl -n default delete pvc -l cnpg.io/cluster=$c
echo "$pvs" | xargs -r kubectl delete pv

# 4. Let Helm recreate the Cluster, and wait for a fresh empty primary.
flux resume hr $hr -n default
flux reconcile hr $hr -n default --force
kubectl -n default wait cluster.postgresql.cnpg.io/$c --for=condition=Ready --timeout=10m
```

Then run the pg_restore from [infrastructure/backup/README.md](../backup/README.md#restore-a-database) for the app, check row counts in one or two of its tables, and `flux resume hr $app -n default` (scale the Deployment back up if Flux does not).

`delete pv` on a `Retain` PV removes only the Kubernetes object; the Longhorn volume stays. In DR there is none; in an in-place restore it is the old data, so remove it in Longhorn once the restore is verified.

**Stale PVs.** Every backup includes every PersistentVolume, `Released` ones too, and Velero brings them back `Available` and pre-bound by name to their old claim. Once the clusters are verified, list the ones nothing is bound to and delete them, so a claim recreated later does not bind to a dead one:

```bash
kubectl get pv -l velero.io/restore-name -o json \
  | jq -r '.items[] | select(.status.phase == "Available" and .spec.claimRef != null) | .metadata.name'
```

**Order.** Wait for the Velero restore to finish, and for the `cnpg-backups-pvc` PodVolumeRestore to be `Completed`, before the pg_restore.

**Older backups.** Backups from before 2026-12-02 still carry a file-level copy of PG_DATA: Velero re-provisions the volume and kopia fills it. That copy was taken while Postgres ran and is not consistent, and CNPG cannot see the restored pod. Use the same reset and restore from the dump.

Not yet drilled end to end. Open points: whether CNPG reuses the restored `<cluster>-ca`, `-server` and `-replication` Secrets (their ownerReferences are stripped) after the Cluster is recreated, and the exact Velero and Flux ordering on a fresh cluster.
