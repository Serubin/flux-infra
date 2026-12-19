# Backup Infrastructure

This directory contains backup configurations for CloudNativePG PostgreSQL databases.

## Overview

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                       CNPG PostgreSQL Backups                               │
│                       (pg_dump to Longhorn)                                 │
├─────────────────────────────────────────────────────────────────────────────┤
│  • kutt-postgresql-cnpg                                                     │
│  • plausible-postgresql-cnpg                                                │
│  • authentik-postgresql-cnpg                                                │
│  • nocodb-postgresql-cnpg                                                   │
└─────────────────────────────────────────────────────────────────────────────┘
```

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                            default namespace                                │
│                                                                             │
│  ┌──────────────────────────────────────────────────────────────────────┐  │
│  │                         CronJob: cnpg-pg-dump-backup                 │  │
│  │                         Schedule: Every 2 hours                      │  │
│  │                         Image: postgres:18-alpine                    │  │
│  └───────────────────────────────────┬──────────────────────────────────┘  │
│                                      │                                      │
│              ┌───────────────────────┼───────────────────────┐              │
│              ▼                       ▼                       ▼              │
│   ┌──────────────────┐    ┌──────────────────┐    ┌──────────────────┐      │
│   │  kutt-pg-cnpg    │    │plausible-pg-cnpg │    │authentik-pg-cnpg │      │
│   │   Port 5432      │    │   Port 5432      │    │   Port 5432      │      │
│   └──────────────────┘    └──────────────────┘    └──────────────────┘      │
│                                      │                                      │
│                                      ▼                                      │
│  ┌──────────────────────────────────────────────────────────────────────┐  │
│  │                    PVC: cnpg-backups-pvc (Encrypted)                 │  │
│  │                    StorageClass: longhorn-encrypted                  │  │
│  │                    Size: 15Gi                                        │  │
│  │                                                                      │  │
│  │    /backups/                                                         │  │
│  │    ├── kutt/                                                         │  │
│  │    │   ├── kutt-20241226-140000.dump                                 │  │
│  │    │   └── ...                                                       │  │
│  │    ├── plausible/                                                    │  │
│  │    │   └── ...                                                       │  │
│  │    ├── authentik/                                                    │  │
│  │    │   └── ...                                                       │  │
│  │    └── nocodb/                                                       │  │
│  │        └── ...                                                       │  │
│  └──────────────────────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────────────────────┘
```

## Backup Schedule & Retention

| Schedule | Every 2 hours (`0 */2 * * *`) |
|----------|-------------------------------|

**Tiered Retention Policy:**

| Tier | Count | Age Range | Purpose |
|------|-------|-----------|---------|
| Hourly | 6 backups | 0-12 hours | Recent granularity |
| 12-Hourly | 4 backups | 12-48 hours | Short-term recovery |
| Daily | 5 backups | 48+ hours | Long-term recovery |

```
Time ──────────────────────────────────────────────────────────────────────▶

Now                    12h ago              48h ago                    7d ago
 │                        │                    │                          │
 ├────────────────────────┼────────────────────┼──────────────────────────┤
 │   6 hourly backups     │  4 twelve-hourly   │       5 daily            │
 │   (every 2 hours)      │     backups        │       backups            │
 └────────────────────────┴────────────────────┴──────────────────────────┘

Maximum backups per database: 15
Total across all databases: 60 dump files
```

> **PVC headroom:** the 15Gi PVC was sized for two databases. Authentik dumps
> are typically small (tens of MB), but verify free space after the first full
> retention cycle (`kubectl exec`/`df` against `cnpg-backups-pvc`) and bump
> `cnpg-backup.pvc.yaml` if utilisation exceeds ~70%.

## Storage

The backup PVC uses standard Longhorn storage (unencrypted):

```
┌─────────────────────────────────────────────────────────────┐
│  PVC: cnpg-backups-pvc                                      │
│  storageClassName: longhorn                                 │
└─────────────────────────────────────────────────────────────┘
               │
               ▼
┌─────────────────────────────────────────────────────────────┐
│  Longhorn Volume                                            │
│  - Unencrypted at rest (allows portable Longhorn backups)   │
│  - Access restricted by Kyverno policy                      │
└─────────────────────────────────────────────────────────────┘
```

**Why unencrypted?** This allows Longhorn's native backup feature to create
portable backups that don't require an encryption key to restore.

---

## Security

### Network Isolation

The backup job is isolated via NetworkPolicy:

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                            NetworkPolicy Rules                              │
├─────────────────────────────────────────────────────────────────────────────┤
│  Pod Selector: app=cnpg-backup                                              │
├─────────────────────────────────────────────────────────────────────────────┤
│  INGRESS: ❌ Denied (no inbound traffic)                                    │
├─────────────────────────────────────────────────────────────────────────────┤
│  EGRESS:                                                                    │
│    ✅ DNS (UDP/TCP 53)                                                      │
│    ✅ PostgreSQL clusters on port 5432:                                     │
│       - kutt-postgresql-cnpg-cluster                                        │
│       - plausible-postgresql-cnpg-cluster                                   │
│       - authentik-postgresql-cnpg-cluster                                   │
│       - nocodb-postgresql-cnpg-cluster                                      │
│    ❌ All other traffic denied                                              │
└─────────────────────────────────────────────────────────────────────────────┘
```

### PVC Access Control (Kyverno)

A Kyverno ValidatingPolicy prevents unauthorized pods from mounting the backup PVC:

```
┌─────────────────────────────────────────────────────────────────────────────┐
│              ValidatingPolicy: restrict-cnpg-backup-pvc-access              │
├─────────────────────────────────────────────────────────────────────────────┤
│  Action: Deny (block violating pods)                                        │
├─────────────────────────────────────────────────────────────────────────────┤
│  Rule: If a pod tries to mount "cnpg-backups-pvc":                          │
│                                                                             │
│    ✅ ALLOW: Pods with label app=cnpg-backup (CronJob and holder)           │
│    ❌ DENY:  All other pods                                                 │
└─────────────────────────────────────────────────────────────────────────────┘
```

---

## Operations

### Trigger Manual Backup

```bash
kubectl create job --from=cronjob/cnpg-pg-dump-backup cnpg-backup-manual -n default
```

### View Backup Logs

```bash
kubectl logs -f job/cnpg-backup-manual -n default
```

### Restore helper pod

`cnpg-restore.pod.yaml` is a `postgres:18-alpine` pod for inspecting and restoring dumps. It is not in `kustomization.yaml`, so Flux never creates it; apply it by hand and delete it when done. It carries `app: cnpg-backup`, which is what Kyverno `restrict-cnpg-backup-pvc-access` admits (any other pod mounting the PVC is denied) and what puts it under the `cnpg-backup-isolation` NetworkPolicy (no ingress, egress only to DNS and the four CNPG services). It mounts `cnpg-backups-pvc` read-only, mounts each app's `password` key at `/secrets/<app>/password`, runs as the image's `postgres` user (70), and exits after an hour.

```bash
kubectl apply -f infrastructure/backup/cnpg-restore.pod.yaml
kubectl -n default wait pod/cnpg-restore --for=condition=Ready --timeout=2m
```

`cnpg-backups-pvc` is ReadWriteOnce. The pod prefers the holder's node; if it sticks in `ContainerCreating` with a Multi-Attach error, the holder is elsewhere or not running yet.

### List Current Backups

```bash
kubectl -n default exec cnpg-restore -- find /backups -name '*.dump' -exec ls -lh {} +
kubectl -n default delete pod cnpg-restore
```

### Restore a Database

The scheduled dumps come from the Postgres 18 client, and `pg_restore` must be at least as new as the `pg_dump` that wrote the archive. The helper pod is an 18 client. Files named `pre-pg18-<app>-*.dump` are one-off rollback dumps from the 16 client, taken by hand before each cluster's move to 18; the retention glob skips them, so delete them by hand.

The restore runs as the app's own database owner, never as a superuser, because the dump comes from offsite storage and `pg_restore` executes its contents. Passwords are read from the mounted Secret files inside the pod and never leave it.

If the cluster does not exist or has no data volume (disaster recovery), recreate it first with [the CNPG restore steps in the Velero README](../velero/README.md#cnpg-databases), then come back here.

`pg_restore -c` also drops and recreates extensions. In plausible the `citext` extension is owned by `postgres`, so the owner's `DROP EXTENSION` fails and rolls the whole restore back (`must be owner of extension citext`). The snippet below takes extension entries out of the restore list and creates each extension with `CREATE EXTENSION IF NOT EXISTS` instead. Extensions that are trusted (such as `citext`) can be created by the owner; one that is not will fail that step before anything is dropped.

With the helper pod running (above), open a shell with `kubectl -n default exec -it cnpg-restore -- sh`, set `app` to `kutt`, `nocodb`, `plausible` or `authentik`, then run the snippet:

```sh
app=plausible
```

```sh restore-snippet
set -eu
: "${app:?set app to kutt, nocodb, plausible or authentik}"
host=$app-postgresql-cnpg-cluster-rw
export PGPASSWORD=$(cat /secrets/$app/password)

# Newest dump; the glob skips the pre-pg18-* rollback files.
dump=$(ls -1t /backups/$app/$app-*.dump | head -1)
echo "restoring $dump"

# Drop extension entries from the restore list, then create the extensions as the owner.
pg_restore -l "$dump" | grep -vE '^[0-9]+; [0-9]+ [0-9]+ (EXTENSION|COMMENT - EXTENSION) ' >/tmp/restore.list
pg_restore -l "$dump" | awk '$4 == "EXTENSION" { print $6 }' >/tmp/extensions
while read -r ext; do
  psql -h "$host" -U "$app" -d "$app" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS \"$ext\""
done </tmp/extensions

pg_restore -h "$host" -U "$app" -d "$app" -c --if-exists --exit-on-error --single-transaction \
  -L /tmp/restore.list "$dump"
```

Check a row count in one or two app tables, then `exit` and `kubectl -n default delete pod cnpg-restore`.

`scripts/test-cnpg-pg-restore.sh` runs this snippet against a Postgres 18 container for plausible and authentik, each as an in-place restore and into a fresh database, and checks that the unfiltered command still fails for plausible.

### Authentik restore drill

`authentik-restore-drill.pod.yaml` proves the newest Authentik dump restores without touching the live database. The pod starts a throwaway Postgres on `127.0.0.1` inside itself (data in an `emptyDir`, password generated at start), restores the newest `authentik-*.dump` into it and prints each table's row count. It mounts no Secret and no service account token, and it never reuses the snippet above, which targets the live database. It carries `app: cnpg-backup` to mount the dumps, and that label also lets it reach the live databases, which is why the host is hard-coded.

```bash
kubectl apply -f infrastructure/backup/authentik-restore-drill.pod.yaml
kubectl -n default wait pod/authentik-restore-drill --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m
kubectl -n default logs authentik-restore-drill
kubectl -n default delete pod authentik-restore-drill
```

Expect `drill complete` and non-zero counts for the core tables (`authentik_core_user`, `authentik_core_group`, `authentik_core_application`). `scripts/test-restore-drills.sh` runs the pod's script against a synthetic dump with no network.

---

## Files Reference

| File | Purpose |
|------|---------|
| `cnpg-backup.cronjob.yaml` | PostgreSQL backup job (every 2 hours) |
| `cnpg-backup.pvc.yaml` | Storage for dumps |
| `cnpg-backup.networkpolicy.yaml` | Network isolation for backup pods |
| `cnpg-backup-pvc.vpol.yaml` | Kyverno policy restricting PVC access |
| `cnpg-backup-holder.deployment.yaml` | Keeps the dump PVC mounted so Velero backs it up |
| `cnpg-restore.pod.yaml` | Restore and inspection pod, applied by hand only (not in `kustomization.yaml`) |
| `authentik-restore-drill.pod.yaml` | Throwaway-Postgres restore check of the newest Authentik dump, applied by hand only |

---

## Offsite backup (Velero)

The `cnpg-backups-pvc` Longhorn volume (pg_dump output) is included in **Velero** filesystem backups to B2, along with other in-scope Longhorn-backed workloads. Schedules and credentials are defined under [infrastructure/velero/](../velero/README.md).

Velero's filesystem backup only reads volumes of running pods, so the short-lived dump Job can't carry the PVC itself. `cnpg-backup-holder` is a `pause` pod that mounts the PVC read-only to keep it in every backup, and the Job pod template excludes the volume with `backup.velero.io/backup-volumes-excludes` so a backup that catches a Job mid-run doesn't fail on it. The holder carries `app: cnpg-backup`, so the Kyverno policy admits it and the `cnpg-backup-isolation` NetworkPolicy blocks all ingress to it.

```bash
velero schedule get -n velero
velero backup get -n velero
```

Restore workflows use the Velero CLI and node agent; see the Velero README linked above.
