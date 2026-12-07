# Longhorn Storage Configuration

This directory contains the Longhorn storage configuration for the cluster.

## Components

- **longhorn.hr.yaml**: HelmRelease for Longhorn installation
- **longhorn.ingress.yaml**: IngressRoute for Longhorn UI access

## Offsite backups

Longhorn is used **only as the CSI provisioner** for local block storage. Offsite backups to object storage are handled by **Velero** (Kopia node agent) — see [infrastructure/velero/README.md](../velero/README.md).

Do not configure a Longhorn backup target in the UI; it is not managed by this repository.

## Storage Settings

Current Longhorn configuration:

- Default replica count: 1
- Reclaim policy: Retain (volumes preserved when PVC deleted)
- Default data path: `/opt/k3s/longhorn`
- Auto-salvage: Enabled

## Stuck VolumeAttachments

Nothing in the cluster strips VolumeAttachment finalizers automatically. The external-attacher removes the finalizer once the CSI driver confirms `ControllerUnpublishVolume`; forcing it earlier can mark a still-attached Longhorn volume as detached and risk a double attach or filesystem corruption.

### Signals

- kube-prometheus-stack alerts `KubePodNotReady` (15m) and `KubeContainerWaiting` (ContainerCreating for 1h), routed to Alertmanager email.
- Pod events `FailedAttachVolume` or `Waiting for detach` (`Multi-Attach error` before Kubernetes 1.35.9).
- A VolumeAttachment deleting for more than ~6 minutes (the attach/detach controller's `maxWaitForUnmountDuration`):

  ```sh
  kubectl get volumeattachments -o custom-columns=NAME:.metadata.name,ATTACHER:.spec.attacher,DEL:.metadata.deletionTimestamp
  ```

### Diagnosis before any finalizer edit

1. Check the Longhorn volume's `status.state` and its tickets in `volumeattachments.longhorn.io` (`longhorn-system`); a stale ticket is the usual blocker.
2. Confirm the engine is detached and no pod still mounts the volume.
3. Only then remove the finalizer from that one VolumeAttachment. Never strip finalizers from all of them at once.

### Root-cause mitigation

`autoDeletePodWhenVolumeDetachedUnexpectedly: false` in `longhorn.hr.yaml` (#218) prevents the single-node remount deadlock, where CNPG recreates pods faster than VolumeAttachments clean up after an instance-manager restart. Watch the signals above during Longhorn upgrades.

## Disk space on /opt

`/opt` is one filesystem shared by Longhorn's disk (`/opt/k3s/longhorn`), containerd images and snapshots (`/opt/k3s/containerd`) and kubelet pod data. Longhorn marks the disk `Schedulable=False: DiskPressure` when its free space drops below `storage-minimal-available-percentage` (25), after which new volumes and replica rebuilds fail. Alerts `LonghornDiskSpaceLow` (warning below 30%, critical below 25%) and `LonghornDiskFillingUp` (projected to cross 25% within 24h) are in `disk-space.rules.yaml`.

Longhorn computes `free / size`, which includes ext4's root reserve, so `df`'s Use% reads about 5 points worse than the alert.

### Current value

```sh
kubectl -n longhorn-system get nodes.longhorn.io -o yaml   # diskStatus.*.storageAvailable / storageMaximum
```

Or the alert's PromQL: `node_filesystem_free_bytes{job="node-exporter", mountpoint="/opt"} / node_filesystem_size_bytes{job="node-exporter", mountpoint="/opt"}`.

### Where it went

```sh
sudo du -xsh /opt/k3s/*
```

### Unused container images

```sh
sudo k3s crictl rmi --prune
```

### Longhorn snapshots by size

```sh
kubectl -n longhorn-system get snapshots.longhorn.io \
  -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volume,SIZE:.status.size,CREATED:.status.creationTime --no-headers | sort -k3 -n
```

Delete stale snapshots from the Longhorn UI.

### The minimum

```sh
kubectl -n longhorn-system get settings.longhorn.io storage-minimal-available-percentage
```

The alert thresholds assume 25; change them in `disk-space.rules.yaml` if the setting changes.
