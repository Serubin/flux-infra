# Velero (Kopia node agent)

Velero backs up workload data with **filesystem backups** (Kopia uploader) to **Backblaze B2** using the AWS S3-compatible API. This replaces Longhorn’s native S3 backup path and uses a separate prefix in the same bucket (`velero-backups/`).

## Layout

| Path | Purpose |
|------|---------|
| [namespace.yaml](namespace.yaml) | `velero` namespace |
| [velero.hr.yaml](velero.hr.yaml) | HelmRelease (controller, node agent, BSL, AWS plugin, and `Schedule` CRs via chart `values.schedules`) |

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

## Plausible ClickHouse

The live ClickHouse data volume (`plausible-clickhouse-data-pvc`) is excluded from every schedule. ClickHouse merges and deletes parts while kopia walks the directory, which cancelled PVBs (`readdirent ...: no such file or directory`) and left whole backups `PartiallyFailed`. Even the copies that finished were not point-in-time consistent.

Instead, a pre-backup hook on the pod (`apps/base/plausible/clickhouse-backup-hook.configmap.yaml`, wired by `pre.hook.backup.velero.io/*` annotations in `clickhouse.hr.yaml`) runs ClickHouse's own `BACKUP DATABASE plausible TO Disk('backups', '<ts>/plausible')` onto a separate PVC, `plausible-clickhouse-backups-pvc` (mounted at `/var/lib/clickhouse-backups`), which Velero backs up normally. The hook also copies the SQL UDFs from `/var/lib/clickhouse/user_defined` (they live outside any database, so `BACKUP DATABASE` misses them) and writes a `COMPLETE` marker last. It then keeps the two newest complete copies and deletes everything else matching the timestamp pattern; other entries such as `lost+found` are never touched. Two are kept so a second backup starting right after the first cannot delete the copy the first is still uploading. The hook uses the container's `CLICKHOUSE_USER`/`CLICKHOUSE_PASSWORD` env, so no credential appears in git, annotations or argv. `on-error: Fail` turns a failed dump into a `PartiallyFailed` backup rather than a silently stale one.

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

## Verification

```bash
kubectl get pods -n velero
velero backup-location get
velero backup create test-backup --wait
velero backup describe test-backup
```

## Restore

Follow [Velero restore documentation](https://velero.io/docs/latest/restore-reference/). FS backups restore pod volume data via the node agent workflow for the target workload.
