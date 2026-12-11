#!/usr/bin/env bash
# make schemas: JSON schemas for kubeconform from the pinned CRD sources (tests/static/crd-sources.lock)
# and from the CRDs that the pinned cert-manager and external-secrets charts ship.
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

need_tools curl helm python3 sha256sum
fetch_charts

sources=()
while IFS=' ' read -r url sha; do
  [[ -n "$url" && "$url" != \#* ]] || continue
  dest="$CACHE/crd-src/$sha-$(basename "$url")"
  fetch_pinned "$url" "$sha" "$dest"
  sources+=("$dest")
done <"$ROOT/tests/static/crd-sources.lock"

chart_crds="$CACHE/crd-src/chart-crds.yaml"
{
  helm template cert-manager "$CACHE/charts/cert-manager-$CERT_MANAGER_VERSION.tgz" --set crds.enabled=true
  helm template external-secrets "$CACHE/charts/external-secrets-$EXTERNAL_SECRETS_VERSION.tgz" --set installCRDs=true
} >"$chart_crds"
sources+=("$chart_crds")

rm -rf -- "$CACHE/schemas"
python3 -I "$ROOT/tests/static/crd2schema.py" "$CACHE/schemas" "${sources[@]}"

for want in cluster.x-k8s.io/cluster_v1beta2 cluster.x-k8s.io/clusterclass_v1beta2 infrastructure.cluster.x-k8s.io/devmachinetemplate_v1beta2 \
  kustomize.toolkit.fluxcd.io/kustomization_v1 helm.toolkit.fluxcd.io/helmrelease_v2 source.toolkit.fluxcd.io/ocirepository_v1 \
  cilium.io/ciliumbgpclusterconfig_v2 cilium.io/ciliumloadbalancerippool_v2 cilium.io/ciliuml2announcementpolicy_v2alpha1 \
  cilium.io/ciliumnetworkpolicy_v2 cert-manager.io/clusterissuer_v1 cert-manager.io/certificate_v1 \
  external-secrets.io/clustersecretstore_v1 external-secrets.io/externalsecret_v1; do
  if [[ -s "$CACHE/schemas/$want.json" ]]; then ok "schema $want"; else bad "schema $want was not generated"; fi
done
finish schemas
