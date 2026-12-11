#!/usr/bin/env bash
# make render: render the fleet the way Flux would (every phase, both LB modes), render every HelmRelease with
# its merged values, validate everything with kubeconform -strict and assert what the design relies on.
# --write-images-lock rewrites config/images.lock from the phase 5 render.
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

need_tools kustomize helm kubeconform python3 openssl yq
fetch_charts
[[ -d "$CACHE/schemas" ]] || bash "$ROOT/tests/static/schemas.sh" >/dev/null

OUT="$CACHE/render"
rm -rf -- "$OUT"

has() { # file needle description
  if grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3 (no '$2' in ${1#"$OUT/"})"; fi
}
lacks() {
  if grep -qF -- "$2" "$1"; then bad "$3 ('$2' present in ${1#"$OUT/"})"; else ok "$3"; fi
}
count_objects() { # file kind name
  yq ea "[.] | map(select(.kind == \"$2\" and .metadata.name == \"$3\")) | length" "$1"
}

for combo in bgp-1 bgp-2 bgp-3 bgp-4 bgp-5 l2-5; do
  mode="${combo%-*}"
  phase="${combo#*-}"
  d="$OUT/$combo"
  if ! python3 -I "$ROOT/tests/static/fleet.py" render --phase "$phase" --mode "$mode" --out "$d" --charts "$CACHE/charts"; then
    bad "$combo: render failed"
    continue
  fi
  unresolved="$(grep -rlF --include='*.yaml' --exclude='values-*' --exclude='helm-*' --exclude-dir=crds -e "\${" "$d" |
    xargs -r grep -LF 'kustomize.toolkit.fluxcd.io/substitute: disabled')" || true # grep exits 1 when no file matches, which is the passing case
  if [[ -n "$unresolved" ]]; then
    bad "$combo: a rendered object still contains \${ ($unresolved)"
  else
    ok "$combo: no unresolved \${ in rendered objects"
  fi
  mapfile -t files < <(find "$d" -name '*.yaml' -not -name 'values-*' -not -path '*/crds/*' | sort)
  if kubeconform_fleet "${files[@]}" >"$d/kubeconform.txt" 2>&1; then
    ok "$combo: kubeconform $(tail -n1 "$d/kubeconform.txt")"
  else
    bad "$combo: kubeconform failed"
    cat "$d/kubeconform.txt"
  fi
done

p1="$OUT/bgp-1/workload-01/helm-workload-01-cilium.yaml"
p5="$OUT/bgp-5/workload-01/helm-workload-01-cilium.yaml"
l5="$OUT/l2-5/workload-01/helm-workload-01-cilium.yaml"
if [[ -f "$p1" && -f "$p5" && -f "$l5" ]]; then
  has "$p1" "kube-proxy-replacement: 'true'" "phase 1 Cilium replaces kube-proxy"
  has "$p1" "cluster-name: workload-01" "phase 1 Cilium has its cluster name"
  has "$p1" "cluster-id: '2'" "phase 1 Cilium has its cluster id"
  has "$p1" "ipam: kubernetes" "phase 1 Cilium uses the node podCIDRs"
  has "$p1" "enable-bgp-control-plane: 'true'" "phase 1 Cilium enables the BGP control plane"
  has "$p1" "value: 10.250.0.20" "phase 1 Cilium talks to the control-plane endpoint from klu-vars-workload-01"
  if [[ "$(count_objects "$p1" Deployment clustermesh-apiserver)" == 0 ]]; then ok "phase 1 Cilium has no clustermesh-apiserver"; else bad "phase 1 renders a clustermesh-apiserver Deployment"; fi
  if [[ "$(count_objects "$p1" Deployment hubble-relay)" == 0 ]]; then ok "phase 1 Cilium has no Hubble relay"; else bad "phase 1 renders a hubble-relay Deployment"; fi
  if [[ "$(count_objects "$p5" Deployment clustermesh-apiserver)" == 1 ]]; then ok "phase 5 Cilium has the clustermesh-apiserver"; else bad "phase 5 renders no clustermesh-apiserver Deployment"; fi
  if [[ "$(count_objects "$p5" Deployment hubble-relay)" == 1 ]]; then ok "phase 5 Cilium has the Hubble relay"; else bad "phase 5 renders no hubble-relay Deployment"; fi
  lacks "$p1" "enable-l2-announcements: 'true'" "bgp mode leaves L2 announcements off"
  has "$p5" "lbipam.cilium.io/ips: 10.251.2.10" "phase 5 clustermesh-apiserver requests its reserved LoadBalancer IP"
  has "$p5" "name: hubble-server-certs" "phase 5 Hubble certificates come from cert-manager"
  has "$p5" "name: klu-vault-hubble" "phase 5 Hubble certificates use the Vault issuer"
  has "$l5" "enable-l2-announcements: 'true'" "l2 mode turns L2 announcements on"
  has "$l5" "lbipam.cilium.io/ips: 10.250.200.74" "l2 mode moves the reserved IPs into the bridge subnet"
else
  bad "Cilium renders missing"
fi
if [[ -f "$OUT/bgp-5/workload-01/workload-01-cilium-config.yaml" ]]; then
  has "$OUT/bgp-5/workload-01/workload-01-cilium-config.yaml" "name: klu-lb-routes" "bgp mode deploys klu-lb-routes"
  lacks "$OUT/bgp-5/workload-01/workload-01-cilium-config.yaml" "CiliumL2AnnouncementPolicy" "bgp mode has no L2 policy"
  lacks "$OUT/l2-5/workload-01/workload-01-cilium-config.yaml" "name: klu-lb-routes" "l2 mode does not deploy klu-lb-routes"
  has "$OUT/l2-5/workload-01/workload-01-cilium-config.yaml" "CiliumL2AnnouncementPolicy" "l2 mode has the L2 policy"
fi
vault="$OUT/bgp-5/shared-services/helm-shared-services-vault.yaml"
if [[ -f "$vault" ]]; then
  yq 'select(.kind == "ConfigMap" and .metadata.name == "vault-config") | .data["extraconfig-from-values.hcl"]' "$vault" >"$OUT/vault.hcl"
  has "$OUT/vault.hcl" 'seal "transit"' "HA Vault uses the transit seal"
  has "$OUT/vault.hcl" 'address = "https://10.250.0.2:30200"' "HA Vault seal address comes from TRANSIT_ADDR"
  has "$OUT/vault.hcl" 'leader_api_addr = "https://vault-2.vault-internal:8200"' "HA Vault retry_join lists all three peers"
  has "$vault" "replicas: 3" "HA Vault has three replicas"
  has "$vault" "storageClassName: local-path" "HA Vault uses the local-path StorageClass"
  has "$vault" "name: VAULT_TOKEN" "HA Vault reads the transit token from a Secret"
fi

probe="$OUT/negative.yaml"
yq '(select(.kind == "ClusterIssuer" and .metadata.name == "klu-vault") | .spec.vault.notAField) = "x"' \
  "$OUT/bgp-5/workload-01/workload-01-cert-manager-config.yaml" >"$probe"
if kubeconform_fleet "$probe" >/dev/null 2>&1; then
  bad "kubeconform accepted an unknown field in a ClusterIssuer: the schemas are not strict"
else
  ok "kubeconform rejects an unknown field in a custom resource"
fi

images="$(jq -r '.images[]' "$OUT/bgp-5/graph.json")"
if [[ "${1:-}" == --write-images-lock ]]; then
  printf '%s\n' "$images" >"$ROOT/config/images.lock"
  ok "config/images.lock written"
elif [[ "$images" == "$(<"$ROOT/config/images.lock")" ]]; then
  ok "config/images.lock equals the rendered image list"
else
  bad "config/images.lock is stale: run make render"
fi
finish render
