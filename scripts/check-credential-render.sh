#!/usr/bin/env bash

# Fails if an app credential renders outside a Secret, or a Secret it reads is not defined in the repo.
# usage: scripts/check-credential-render.sh [repo-root]   (needs kustomize, helm, yq, network for charts; no cluster)

set -euo pipefail

root=${1:-$(git rev-parse --show-toplevel)}
cd "$root"

# HelmReleases whose charts are rendered, and the values that count as credentials.
releases="kube-prometheus-stack nocodb kutt vaultwarden lacework-agent"
cred_vars="NOREPLY_PASSWORD YUBICO_SECRET_KEY LACEWORK_TOKEN"
cred_keys="grafana-auth-secrets/GRAFANA_CLIENT_SECRET kutt-auth-secrets/KUTT_CLIENT_SECRET nocodb-secrets/JWT_SECRET nocodb-secrets/NC_DB nocodb-secrets/password noreply-email-secrets/NOREPLY_PASSWORD"

fails=$(mktemp)
work=$(mktemp -d)
trap 'rm -rf "$fails" "$work"' EXIT
fail() { echo "FAIL: $*" | tee -a "$fails" >&2; }

has_word() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }
marker() { printf 'CREDMARK_%s' "$1" | tr -c 'A-Za-z0-9_\n' '_'; }

# Same path and flags as the prod-apps Kustomization.
kustomize build apps/prod --load-restrictor=LoadRestrictionsNone > "$work/apps.yaml"
kustomize build configs/prod --load-restrictor=LoadRestrictionsNone > "$work/configs.yaml"

# Flux substitutes ${VAR} from cluster-secrets; do the same with a marker for each credential.
: > "$work/subst.sed"
for var in $(yq -r '(.stringData // .data) | keys | .[]' configs/prod/cluster-secrets.sops.yaml); do
  if has_word "$cred_vars" "$var"; then val=$(marker "$var"); else val=dummy-value; fi
  printf 's|\\${%s}|%s|g\n' "$var" "$val" >> "$work/subst.sed"
done
sed -f "$work/subst.sed" "$work/apps.yaml" > "$work/apps.subst.yaml"

has_marker='select(([.. | select(tag == "!!str") | select(test("CREDMARK_"))] | length) > 0)'

# A literal credential in any built object but a Secret is readable by anyone who can list it.
yq -N -r "select(.kind != \"Secret\") | $has_marker | .kind + \"/\" + .metadata.name" "$work/apps.subst.yaml" |
  sort -u | while read -r id; do fail "$id holds a credential"; done

# Secrets defined in the repo, as "namespace name key" lines; chart-rendered Secrets are added below.
secret_keys='select(.kind == "Secret") | ((.metadata.namespace // "default") + " " + .metadata.name) as $id | ((.stringData // {}) * (.data // {})) | keys | .[] | $id + " " + .'
{ yq -N -r "$secret_keys" "$work/apps.yaml"; yq -N -r "$secret_keys" "$work/configs.yaml"; } > "$work/defined.txt"
: > "$work/refs.txt"

chart_url() { yq -N -r "select(.metadata.name == \"$1\") | .spec.url" charts/*.chart.yaml | grep -v '^$' | head -n 1; }

for rel in $releases; do
  d="$work/$rel"; mkdir -p "$d"
  yq "select(.kind == \"HelmRelease\" and .metadata.name == \"$rel\")" "$work/apps.subst.yaml" > "$d/hr.yaml"
  [ -s "$d/hr.yaml" ] || { fail "HelmRelease $rel not found in apps/prod"; continue; }

  chart=$(yq -r '.spec.chart.spec.chart' "$d/hr.yaml")
  version=$(yq -r '.spec.chart.spec.version' "$d/hr.yaml")
  url=$(chart_url "$(yq -r '.spec.chart.spec.sourceRef.name' "$d/hr.yaml")")
  case "$url" in
    oci://*) helm pull "$url/$chart" --version "$version" --untar --untardir "$d/chart" > /dev/null ;;
    *) helm pull "$chart" --repo "$url" --version "$version" --untar --untardir "$d/chart" > /dev/null ;;
  esac

  # valuesFrom targetPath values land on top of spec.values, list elements included.
  yq '.spec.values // {}' "$d/hr.yaml" > "$d/values.yaml"
  n=$(yq '(.spec.valuesFrom // []) | length' "$d/hr.yaml")
  i=0
  while [ "$i" -lt "$n" ]; do
    ref=$(yq -r ".spec.valuesFrom[$i] | .name + \"/\" + .valuesKey" "$d/hr.yaml")
    path=$(yq -r ".spec.valuesFrom[$i].targetPath" "$d/hr.yaml")
    if has_word "$cred_keys" "$ref"; then val=$(marker "$ref"); else val=dummy-value; fi
    VAL=$val yq -i ".$path = strenv(VAL)" "$d/values.yaml"
    printf '%s %s\n' "$(yq -r '.metadata.namespace // "default"' "$d/hr.yaml")" "$ref" | tr '/' ' ' >> "$work/refs.txt"
    i=$((i + 1))
  done

  helm template "$rel" "$d/chart/$chart" --namespace default --skip-crds \
    -f "$d/values.yaml" > "$d/rendered.yaml"

  # spec.postRenderers[].kustomize, applied in order like the helm-controller does.
  pr=$(yq '(.spec.postRenderers // []) | length' "$d/hr.yaml")
  i=0
  while [ "$i" -lt "$pr" ]; do
    mkdir -p "$d/pr$i"
    cp "$d/rendered.yaml" "$d/pr$i/rendered.yaml"
    yq ".spec.postRenderers[$i].kustomize * {\"resources\": [\"rendered.yaml\"]}" "$d/hr.yaml" > "$d/pr$i/kustomization.yaml"
    kustomize build "$d/pr$i" > "$d/rendered.next.yaml"
    mv "$d/rendered.next.yaml" "$d/rendered.yaml"
    i=$((i + 1))
  done

  yq -N -r "select(.kind != \"Secret\") | $has_marker | .kind + \"/\" + .metadata.name" "$d/rendered.yaml" |
    sort -u | while read -r id; do fail "$id (chart $rel) renders a credential outside a Secret"; done

  yq -N -r "$secret_keys" "$d/rendered.yaml" >> "$work/defined.txt"
  yq -N -r 'select(.kind != "Secret") | (.metadata.namespace // "default") as $ns | .. | select(tag == "!!map" and has("secretKeyRef")) | .secretKeyRef | select((.optional // false) == false) | $ns + " " + .name + " " + .key' "$d/rendered.yaml" >> "$work/refs.txt"
done

sort -u "$work/refs.txt" | while read -r ns name key; do
  grep -qxF -- "$ns $name $key" "$work/defined.txt" || fail "Secret $name key $key is referenced from namespace $ns but not defined there"
done

if [ -s "$fails" ]; then
  exit 1
fi
echo PASS
