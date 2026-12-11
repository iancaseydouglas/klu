#!/usr/bin/env bash
# make render: render the fleet the way Flux would (every phase, both LB modes, both routing modes, the control
# cluster alone and a one-cluster fleet), render every HelmRelease with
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

for combo in bgp-0 bgp-1 bgp-2 bgp-3 bgp-4 bgp-5 l2-5 vxlan-5 one-2; do
  mode="${combo%-*}"
  phase="${combo#*-}"
  extra=()
  case "$mode" in
    vxlan)
      mode=bgp
      extra=(--routing vxlan)
      ;;
    one)
      mode=bgp
      extra=(--clusters workload-01)
      ;;
  esac
  d="$OUT/$combo"
  if ! python3 -I "$ROOT/tests/static/fleet.py" render --phase "$phase" --mode "$mode" "${extra[@]+"${extra[@]}"}" --out "$d" --charts "$CACHE/charts"; then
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
v5="$OUT/vxlan-5/workload-01/helm-workload-01-cilium.yaml"
if [[ "$(jq -r '[.applied[] | select(.kind == "Cluster")] | length' "$OUT/bgp-0/graph.json")" == 0 ]]; then
  ok "phase 0 creates no cluster"
else
  bad "phase 0 renders a Cluster object"
fi
if [[ "$(jq -r '.helmreleases | length' "$OUT/bgp-0/graph.json")" == 0 ]]; then ok "phase 0 has no HelmRelease"; else bad "phase 0 renders a HelmRelease"; fi
if [[ "$(jq -r '[.applied[] | select(.kind == "ClusterClass")] | length' "$OUT/bgp-0/graph.json")" == 1 ]]; then
  ok "phase 0 has the ClusterClass ready for clusters"
else
  bad "phase 0 renders no ClusterClass"
fi
if [[ "$(jq -r '[.applied[] | select(.kind == "Cluster") | .name] | join(" ")' "$OUT/one-2/graph.json")" == workload-01 ]]; then
  ok "a one-cluster fleet creates only that cluster"
else
  bad "the one-cluster render does not hold exactly Cluster workload-01"
fi
if [[ -f "$OUT/one-2/workload-01/values-workload-01-cilium.yaml" ]]; then
  if [[ "$(yq '.clustermesh.config.clusters | map(.name) | join(" ")' "$OUT/one-2/workload-01/values-workload-01-cilium.yaml")" == workload-01 ]]; then
    ok "a one-cluster fleet meshes with nothing else"
  else
    bad "the one-cluster mesh lists a cluster that is not enabled"
  fi
  if [[ "$(yq '.clustermesh.config.clusters | length' "$OUT/bgp-5/workload-01/values-workload-01-cilium.yaml")" == 3 ]]; then
    ok "the full fleet meshes three clusters"
  else
    bad "the full mesh does not list three clusters"
  fi
fi
if [[ -f "$p1" && -f "$p5" && -f "$l5" && -f "$v5" ]]; then
  has "$p1" "kube-proxy-replacement: 'true'" "phase 1 Cilium replaces kube-proxy"
  has "$p1" "cluster-name: workload-01" "phase 1 Cilium has its cluster name"
  has "$p1" "cluster-id: '2'" "phase 1 Cilium has its cluster id"
  has "$p1" "ipam: kubernetes" "phase 1 Cilium uses the node podCIDRs"
  has "$p1" "enable-bgp-control-plane: 'true'" "phase 1 Cilium enables the BGP control plane"
  has "$p1" "routing-mode: native" "native mode routes without a tunnel"
  has "$p1" "ipv4-native-routing-cidr: 10.8.0.0/13" "native mode does not masquerade inside the pod supernet"
  has "$p1" "enable-bpf-masquerade: 'true'" "native mode masquerades in eBPF"
  has "$p1" "enable-host-legacy-routing: 'true'" "native mode keeps the host stack for forwarding (Docker DNS)"
  has "$p1" "auto-direct-node-routes: 'false'" "native mode leaves pod routes to BGP and FRR"
  has "$v5" "routing-mode: tunnel" "vxlan mode tunnels"
  has "$v5" "tunnel-protocol: vxlan" "vxlan mode uses VXLAN"
  has "$v5" "enable-bpf-masquerade: 'false'" "vxlan mode masquerades as before"
  lacks "$v5" "ipv4-native-routing-cidr" "vxlan mode sets no native routing CIDR"
  has "$l5" "routing-mode: tunnel" "l2 mode tunnels"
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
if [[ -f "$OUT/bgp-1/workload-01/workload-01-cilium-config.yaml" ]]; then
  has "$OUT/bgp-1/workload-01/workload-01-cilium-config.yaml" "kind: CiliumBGPClusterConfig" "phase 1 peers with FRR"
  has "$OUT/bgp-1/workload-01/workload-01-cilium-config.yaml" "value: 10.251.0.0/16 10.8.0.0/13" "native mode routes the LoadBalancer and pod supernets via FRR"
  has "$OUT/vxlan-5/workload-01/workload-01-cilium-config.yaml" "value: 10.251.0.0/16" "vxlan mode routes the LoadBalancer supernet via FRR"
  lacks "$OUT/vxlan-5/workload-01/workload-01-cilium-config.yaml" "10.8.0.0/13" "vxlan mode leaves pod traffic to the tunnel"
else
  bad "phase 1 renders no cilium-config"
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
