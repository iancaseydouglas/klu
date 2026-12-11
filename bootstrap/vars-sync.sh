#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/vars-sync.sh [--phase N]

Writes the runtime inputs of the fleet to '$MGMT_CLUSTER', namespace $FLEET_NAMESPACE:
  ConfigMap klu-vars            phase, enabled clusters, LB mode, routing mode, reserved LB IPs,
                                registry, FRR, TRANSIT_ADDR, the lab CA and PKI root CA (base64,
                                empty until they exist)
  ConfigMap klu-vars-<cluster>  cluster id, ASN, LB pool and, once Cluster API reports the
                                control-plane endpoint, CP_HOST / CP_PORT
and copies each <cluster>-kubeconfig Secret to .secrets/kubeconfigs/<cluster>. A cluster that is
defined but not enabled loses its klu-vars-<cluster>, its onboarding record and its kubeconfig.
--phase raises the recorded phase (.state/phase); it never lowers it.
EOF
}

apply_configmap() { # name key=value...
  local name=$1 out
  shift
  local args=()
  local kv
  for kv in "$@"; do args+=("--from-literal=$kv"); done
  out="$(kc mgmt -n "$FLEET_NAMESPACE" create configmap "$name" "${args[@]}" --dry-run=client -o yaml |
    kc mgmt -n "$FLEET_NAMESPACE" apply -f -)"
  case "$out" in
    *" unchanged")
      unchanged "$out"
      return 1
      ;;
    *)
      changed "$out"
      return 0
      ;;
  esac
}

b64_or_empty() {
  if [[ -s "$1" ]]; then base64 -w0 "$1"; fi
}

request_reconcile() {
  kc mgmt -n "$FLEET_NAMESPACE" annotate kustomizations.kustomize.toolkit.fluxcd.io --all --overwrite \
    "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null 2>&1 || return 0
  log "klu-vars changed: reconciliation requested for every Kustomization in $FLEET_NAMESPACE"
}

sync_global() {
  local phase=$1 l2=false c key dir mesh="" routing=tunnel native_cidr="" masq=false legacy=false direct=false
  [[ "$LB_MODE" == l2 ]] && l2=true
  if [[ "$ROUTING_MODE" == native ]]; then
    routing=native
    native_cidr=$POD_SUPERNET
    masq=$BPF_MASQUERADE
    direct=$AUTO_DIRECT_NODE_ROUTES
    [[ "$BPF_HOST_ROUTING" == true ]] || legacy=true
  fi
  local kv=(
    "KLU_PHASE=$phase"
    "LB_MODE=$LB_MODE"
    "L2_ENABLED=$l2"
    "ZOT_ADDR=$ZOT_IP:$ZOT_PORT"
    "FRR_IP=$FRR_IP"
    "FRR_ASN=$FRR_ASN"
    "ROUTING_MODE=$ROUTING_MODE"
    "CILIUM_ROUTING_MODE=$routing"
    "NATIVE_ROUTING_CIDR=$native_cidr"
    "AUTO_DIRECT_NODE_ROUTES=$direct"
    "BPF_MASQUERADE=$masq"
    "BPF_HOST_LEGACY_ROUTING=$legacy"
    "NODE_ROUTE_CIDRS=$(node_route_cidrs)"
    "TRANSIT_ADDR=https://$(mgmt_node_ip):$TRANSIT_NODEPORT"
    "VAULT_LB_IP=$(lb_var VAULT_IP)"
    "VM_LB_IP=$(lb_var VM_IP)"
    "GRAFANA_LB_IP=$(lb_var GRAFANA_IP)"
    "BUSYBOX_IMAGE=$BUSYBOX_IMAGE"
    "CURL_IMAGE=$CURL_IMAGE"
  )
  while IFS= read -r c; do
    key="${c^^}"
    dir=disabled
    if in_phase "$phase" "$c"; then
      dir=$c
      mesh="${mesh:+$mesh, }{name: $c, port: 2379, ips: [$(cluster_lb_var "$c" MESH_IP)]}"
    fi
    kv+=("CLUSTER_DIR_${key//-/_}=$dir")
  done < <(defined_clusters)
  kv+=("MESH_CLUSTERS=[$mesh]")
  kv+=("LAB_CA_B64=$(b64_or_empty "$SECRETS_DIR/lab-ca/ca.crt")")
  kv+=("PKI_ROOT_CA_B64=$(b64_or_empty "$SECRETS_DIR/pki/klu-root-ca.crt")")
  if apply_configmap klu-vars "${kv[@]}"; then
    request_reconcile
  fi
}

sync_cluster() {
  local c=$1 host port kubeconfig tmp
  local kv=(
    "CLUSTER_ID=$(cluster_var "$c" ID)"
    "LOCAL_ASN=$(cluster_var "$c" ASN)"
    "POD_CIDR=$(cluster_var "$c" POD_CIDR)"
    "LB_POOL_CIDR=$(cluster_lb_var "$c" POOL)"
    "MESH_LB_IP=$(cluster_lb_var "$c" MESH_IP)"
    "ECHO_LB_IP=$(cluster_lb_var "$c" ECHO_IP)"
  )
  host="$(kc mgmt -n "$FLEET_NAMESPACE" get cluster "$c" -o jsonpath='{.spec.controlPlaneEndpoint.host}' 2>/dev/null)" || host=""
  port="$(kc mgmt -n "$FLEET_NAMESPACE" get cluster "$c" -o jsonpath='{.spec.controlPlaneEndpoint.port}' 2>/dev/null)" || port=""
  if [[ -n "$host" && -n "$port" && "$port" != 0 ]]; then
    kv+=("CP_HOST=$host" "CP_PORT=$port")
  else
    log "cluster $c has no control-plane endpoint yet; CP_HOST/CP_PORT not written"
  fi
  if apply_configmap "klu-vars-$c" "${kv[@]}" && [[ -n "$host" ]]; then
    kc mgmt -n "$FLEET_NAMESPACE" annotate helmrelease "$c-cilium" --overwrite \
      "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null 2>&1 ||
      log "HelmRelease $c-cilium not present yet; it will read klu-vars-$c when created"
  fi

  if kc mgmt -n "$FLEET_NAMESPACE" get secret "$c-kubeconfig" >/dev/null 2>&1; then
    kubeconfig="$(kubeconfig_path "$c")"
    tmp="$(mktmp)"
    kc mgmt -n "$FLEET_NAMESPACE" get secret "$c-kubeconfig" -o jsonpath='{.data.value}' | base64 -d >"$tmp"
    if [[ -f "$kubeconfig" ]] && cmp -s "$tmp" "$kubeconfig"; then
      unchanged "kubeconfig $kubeconfig"
    else
      install -m 600 "$tmp" "$kubeconfig"
      changed "kubeconfig $kubeconfig written"
    fi
  fi
}

drop_cluster() {
  local c=$1
  kc mgmt -n "$FLEET_NAMESPACE" delete configmap "klu-vars-$c" "vault-onboarded-$c" --ignore-not-found >/dev/null
  if [[ -f "$(kubeconfig_path "$c")" ]]; then
    rm -f -- "$(kubeconfig_path "$c")"
    changed "kubeconfig of disabled cluster $c removed"
  fi
}

main() {
  local phase="" c have
  while (($# > 0)); do
    case "$1" in
      -h | --help)
        usage
        return 0
        ;;
      --phase)
        [[ $# -ge 2 ]] || die "--phase needs a value (0-5)"
        phase=$2
        shift 2
        ;;
      *) die "unknown argument '$1' (see --help)" ;;
    esac
  done
  need docker kubectl base64 cmp
  check_selection
  have="$(current_phase)"
  phase="${phase:-$have}"
  valid_phase "$phase" || die "no phase recorded in .state/phase and none given: use --phase 0..5"
  ((phase >= have)) || phase=$have
  mkdir -p "$STATE_DIR"
  printf '%s\n' "$phase" >"$STATE_DIR/phase"
  ensure_private_dir "$SECRETS_DIR" "$KUBECONFIG_DIR"

  kc mgmt get namespace "$FLEET_NAMESPACE" >/dev/null 2>&1 || kapply mgmt -f "$KLU_ROOT/clusters/local/mgmt/flux/namespace.yaml"
  sync_global "$phase"
  while IFS= read -r c; do
    if in_phase "$phase" "$c"; then sync_cluster "$c"; else drop_cluster "$c"; fi
  done < <(defined_clusters)
}

main "$@"
