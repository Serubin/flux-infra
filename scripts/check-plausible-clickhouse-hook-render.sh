#!/usr/bin/env bash

# Fails if Flux postBuild substitution on prod-apps could rewrite the plausible-clickhouse backup hook.
# usage: scripts/check-plausible-clickhouse-hook-render.sh   (needs kustomize, yq; no cluster)

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

fail() { echo "FAIL: $*" >&2; exit 1; }

key=kustomize.toolkit.fluxcd.io/substitute
sel='select(.kind=="ConfigMap" and .metadata.name=="plausible-clickhouse-backup-hook")'

# Same path and flags as the prod-apps Kustomization.
built=$(kustomize build apps/prod --load-restrictor=LoadRestrictionsNone)
count=$(printf '%s\n' "$built" | yq ea "[$sel] | length")
[ "$count" = 1 ] || fail "expected exactly one plausible-clickhouse-backup-hook ConfigMap in apps/prod, found $count"
cm=$(printf '%s\n' "$built" | yq "$sel")

# Flux honours the opt-out as either an annotation or a label.
opt_out=$(printf '%s\n' "$cm" | yq ".metadata.annotations[\"$key\"] == \"disabled\" or .metadata.labels[\"$key\"] == \"disabled\"")
if [ "$opt_out" = true ]; then
  echo PASS
  exit 0
fi

# Substitution is on: Flux would rewrite any ${...} in the data.
data=$(printf '%s\n' "$cm" | yq -r '.data[]') || fail "yq could not read the hook ConfigMap data"
# grep exits 1 for no match, which is the passing case; anything higher is an error.
exprs=$(printf '%s\n' "$data" | { grep -oE '\$\{[^}]*\}' || [ $? -eq 1 ]; } | sort -u) || fail "could not scan the hook ConfigMap data"
[ -z "$exprs" ] || fail "$key is not disabled and Flux would rewrite: $(printf '%s' "$exprs" | tr '\n' ' ')"
echo PASS
