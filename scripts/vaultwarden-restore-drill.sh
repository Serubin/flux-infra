#!/usr/bin/env bash
# Labels or deletes the Vaultwarden restore drill's volume, only once it is proven not to be the live one.
# usage: scripts/vaultwarden-restore-drill.sh label|cleanup vaultwarden-restore-drill   (needs kubectl)

set -euo pipefail

scratch=vaultwarden-restore-drill
claim=vaultwarden-data-vaultwarden-0

refuse() { echo "REFUSED: $*. Nothing was changed." >&2; exit 1; }

# lookup <what> <kubectl args...>: prints a non-empty result or refuses.
lookup() {
  local what=$1 value
  shift
  value=$(kubectl "$@") || refuse "could not look up $what"
  [ -n "$value" ] || refuse "$what is empty"
  printf '%s' "$value"
}

# gone <kubectl get args...>: fails while the object still exists or cannot be checked.
gone() {
  local out
  out=$(kubectl "$@" --ignore-not-found -o name) || return 1
  [ -z "$out" ] || { echo "STILL PRESENT: $out" >&2; return 1; }
}

# excluded <kubectl get args...>: fails unless the object carries the backup exclusion label.
excluded() {
  local value
  value=$(kubectl "$@" -o 'jsonpath={.metadata.labels.velero\.io/exclude-from-backup}') || value=
  [ "$value" = true ] || { echo "FAILED: 'kubectl $*' does not show velero.io/exclude-from-backup=true; run the label action again" >&2; return 1; }
}

action=${1:-}
ns=${2:-}
case "$action" in label | cleanup) ;; *) refuse "usage: $0 label|cleanup $scratch" ;; esac
[ "$ns" = "$scratch" ] || refuse "namespace '$ns' is not $scratch"

pv=$(lookup "the restored claim's volume" -n "$scratch" get pvc "$claim" -o 'jsonpath={.spec.volumeName}')
live_pv=$(lookup "the live claim's volume" -n default get pvc "$claim" -o 'jsonpath={.spec.volumeName}')
lh=$(lookup "the restored Longhorn volume" get pv "$pv" -o 'jsonpath={.spec.csi.volumeHandle}')
live_lh=$(lookup "the live Longhorn volume" get pv "$live_pv" -o 'jsonpath={.spec.csi.volumeHandle}')
claim_ns=$(lookup "the claimRef of $pv" get pv "$pv" -o 'jsonpath={.spec.claimRef.namespace}')
echo "restored volume $pv (longhorn $lh); live volume $live_pv (longhorn $live_lh)"
[ "$pv" != "$live_pv" ] || refuse "the restored claim uses the live volume"
[ "$lh" != "$live_lh" ] || refuse "the restored volume is backed by the live Longhorn volume"
[ "$claim_ns" = "$scratch" ] || refuse "$pv is claimed from namespace '$claim_ns'"

if [ "$action" = label ]; then
  kubectl -n "$scratch" label pod,pvc -l app.kubernetes.io/name=vaultwarden velero.io/exclude-from-backup=true
  kubectl label pv "$pv" velero.io/exclude-from-backup=true
  pods=$(kubectl -n "$scratch" get pod -l app.kubernetes.io/name=vaultwarden -o name) || pods=
  [ -n "$pods" ] || { echo "FAILED: no pod labelled app.kubernetes.io/name=vaultwarden in $scratch; run the label action again" >&2; exit 1; }
  for pod in $pods; do excluded -n "$scratch" get "$pod"; done
  excluded -n "$scratch" get pvc "$claim"
  excluded get pv "$pv"
  echo "labelled: the scratch pod, claim and PV are excluded from backups"
  exit 0
fi

trap 'echo "cleanup did not finish: check namespace $scratch, PV $pv and Longhorn volume $lh by hand" >&2' ERR
kubectl delete namespace "$scratch"
kubectl delete pv "$pv"
kubectl -n longhorn-system delete volumes.longhorn.io "$lh"
gone get namespace "$scratch"
gone get pv "$pv"
gone -n longhorn-system get volumes.longhorn.io "$lh"
echo "cleanup complete: the namespace, PV and Longhorn volume are gone"
