#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<'EOF'
usage: bootstrap/up.sh [--phase N] [--recover]

Brings the fleet up to phase N (default 5). Phases are cumulative and every step is
idempotent, so the command is safe to interrupt and re-run.

  1  network, registry, management cluster, Cluster API, Flux, workload-01 with Cilium
  2  FRR + BGP, shared-services and workload-02, ClusterMesh, demo workloads
  3  Transit Vault, HA Vault, PKI, per-cluster Kubernetes auth
  4  cert-manager and External Secrets on every workload cluster
  5  observability hub and spokes, Hubble relay on Vault-issued certificates

--recover   only after a restart of the management node container: re-export its kubeconfig,
            unseal the Transit Vault and re-sync the variables. Never repairs CAPD clusters.

Environment: LB_MODE=bgp|l2 (default from config/klu.env), HOST_ROUTES=1 (apply the WSL host
route, sudo-gated), T_CLUSTER / T_FLUX / T_ROLLOUT / T_NODE (wait budgets in seconds).
EOF
}

STEP=startup
on_exit() {
  local rc=$?
  klu_cleanup
  ((rc == 0)) || printf 'FAILED at step: %s (exit %d)\n' "$STEP" "$rc" >&2
}
trap on_exit EXIT

step() {
  STEP="$*"
  printf '\n==> %s\n' "$STEP"
}

run() { bash "$BOOTSTRAP_DIR/$1" "${@:2}"; }

has_endpoint() {
  [[ -n "$(kc mgmt -n "$FLEET_NAMESPACE" get cluster "$1" -o jsonpath='{.spec.controlPlaneEndpoint.host}' 2>/dev/null)" ]]
}
api_answers() { kc "$1" --request-timeout=5s get --raw /readyz; }
flux_ready() { # kind name
  [[ "$(kc mgmt -n "$FLEET_NAMESPACE" get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]]
}
fleet_at_phase() {
  [[ "$(kc mgmt -n "$FLEET_NAMESPACE" get kustomization klu-fleet -o jsonpath='{.spec.path}' 2>/dev/null)" == *"/phase$1" ]]
}
stack_at_phase() { # cluster phase
  [[ "$(kc mgmt -n "$FLEET_NAMESPACE" get kustomization "$1-stack" -o jsonpath='{.spec.path}' 2>/dev/null)" == *"/phase$2" ]]
}
# Ready means: condition Ready=True for the current generation of the object.
NOT_READY='.items[] | select((.status.observedGeneration // 0) != .metadata.generation or
  ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0)'
all_ready() {
  kc mgmt -n "$FLEET_NAMESPACE" get kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io -o json |
    jq -e "[$NOT_READY] | length == 0"
}
not_ready_names() {
  kc mgmt -n "$FLEET_NAMESPACE" get kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io -o json |
    jq -r "$NOT_READY | \"\(.kind)/\(.metadata.name)\"" | paste -sd' '
}

recover() {
  step "management cluster kubeconfig"
  run mgmt.sh
  if [[ -s "$SECRETS_DIR/transit/init.json" ]]; then
    step "unseal the Transit Vault"
    run transit-vault.sh
  fi
  step "variables"
  run vars-sync.sh
  step "state"
  run verify.sh doctor
}

main() {
  local phase=5 do_recover=0 c
  while (($# > 0)); do
    case "$1" in
      -h | --help)
        usage
        return 0
        ;;
      --phase)
        [[ $# -ge 2 ]] || die "--phase needs a value (1-5)"
        phase=$2
        shift 2
        ;;
      --recover)
        do_recover=1
        shift
        ;;
      *) die "unknown argument '$1' (see --help)" ;;
    esac
  done
  valid_phase "$phase" || die "phase must be 1..5, got '$phase'"
  valid_mode "$LB_MODE" || die "LB_MODE must be bgp or l2, got '$LB_MODE'"
  mkdir -p "$STATE_DIR"
  if [[ -f "$STATE_DIR/lb-mode" && "$(<"$STATE_DIR/lb-mode")" != "$LB_MODE" ]]; then
    die "the fleet was built with LB_MODE=$(<"$STATE_DIR/lb-mode"), now LB_MODE=$LB_MODE: reserved IPs and certificates differ, run make down first"
  fi
  if ((do_recover == 1)); then
    recover
    return 0
  fi
  local have
  have="$(current_phase)"
  ((phase >= have)) || phase=$have

  step "preflight"
  if mgmt_exists; then
    MIN_MEM_GIB=0 MIN_DISK_GB=0 run preflight.sh
  else
    run preflight.sh
  fi
  printf '%s\n' "$LB_MODE" >"$STATE_DIR/lb-mode"

  step "docker network"
  run network.sh
  step "registry"
  run registry.sh
  if ((phase >= 2)); then
    step "FRR router"
    run frr.sh
  fi
  step "management cluster"
  run mgmt.sh
  step "Cluster API"
  run capi.sh
  step "push charts and fleet artifact"
  run push.sh
  step "variables (phase $phase, LB_MODE=$LB_MODE)"
  run vars-sync.sh --phase "$phase"
  step "seed (Cilium CA)"
  run seed.sh --phase 1
  step "Flux"
  run flux.sh
  kc mgmt -n "$FLEET_NAMESPACE" annotate ocirepository klu --overwrite "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null
  wait_until "Kustomization klu-fleet at phase $phase" "$T_SHORT" 3 fleet_at_phase "$phase" ||
    die "Kustomization klu-fleet did not reach phase $phase within ${T_SHORT}s (kubectl -n $FLEET_NAMESPACE describe kustomization klu-root)"

  while IFS= read -r c; do
    wait_until "Kustomization $c-stack at phase $phase" "$T_SHORT" 3 stack_at_phase "$c" "$phase" ||
      die "Kustomization $c-stack did not reach phase $phase within ${T_SHORT}s (kubectl -n $FLEET_NAMESPACE describe kustomization klu-fleet)"
  done < <(cluster_list "$phase")

  while IFS= read -r c; do
    step "[$c] control-plane endpoint"
    wait_until "Cluster $c to report a control-plane endpoint" "$T_CLUSTER" 5 has_endpoint "$c" ||
      die "Cluster $c has no control-plane endpoint after ${T_CLUSTER}s (kubectl -n $FLEET_NAMESPACE describe cluster $c)"
  done < <(cluster_list "$phase")
  step "variables (control-plane endpoints, kubeconfigs)"
  run vars-sync.sh
  while IFS= read -r c; do
    step "[$c] API server and Cilium"
    [[ -f "$(kubeconfig_path "$c")" ]] || die "no kubeconfig Secret $c-kubeconfig yet; re-run make phase$phase"
    wait_until "API server of $c" "$T_CLUSTER" 5 api_answers "$c" ||
      die "API server of $c not answering /readyz within ${T_CLUSTER}s"
    wait_until "Kustomization $c-cilium-ready" "$T_CLUSTER" 10 flux_ready kustomization "$c-cilium-ready" ||
      die "Kustomization $c-cilium-ready not Ready within ${T_CLUSTER}s (kubectl -n $FLEET_NAMESPACE get kustomizations,helmreleases)"
  done < <(cluster_list "$phase")

  if ((phase >= 3)); then
    step "seed (lab CA, Vault listener certificates)"
    run seed.sh --phase "$phase"
    step "Transit Vault"
    run transit-vault.sh
    step "HA Vault bootstrap"
    run vault-bootstrap.sh
    while IFS= read -r c; do
      step "[$c] Vault Kubernetes auth"
      run vault-onboard.sh "$c"
    done < <(cluster_list "$phase")
    step "variables (CA bundles)"
    run vars-sync.sh
  fi

  step "wait for every Flux object in $FLEET_NAMESPACE"
  wait_until "all Kustomizations and HelmReleases Ready" "$T_FLUX" 10 all_ready ||
    die "not Ready after ${T_FLUX}s: $(not_ready_names)"

  if ((phase >= 2)) && [[ "$LB_MODE" == bgp ]]; then
    step "host route"
    if [[ "${HOST_ROUTES:-0}" == 1 ]]; then
      run host-routes.sh apply
    else
      log "to reach LoadBalancer IPs from WSL: make host-routes"
    fi
  fi

  STEP=summary
  printf '\n==> phase %s is up (LB_MODE=%s, %ds). next: make verify-phase%s\n' "$phase" "$LB_MODE" "$SECONDS" "$phase"
}

main "$@"
