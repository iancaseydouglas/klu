#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/flux.sh

Installs the Flux $FLUX_VERSION controllers into '$MGMT_CLUSTER' and applies
clusters/local/mgmt/flux (namespace $FLEET_NAMESPACE, OCIRepository klu, Kustomization klu-root).
The ConfigMap klu-vars must exist first (bootstrap/vars-sync.sh).
EOF
}

FLUX_DEPLOYMENTS=(source-controller kustomize-controller helm-controller notification-controller)

flux_at_pin() {
  local d v
  for d in "${FLUX_DEPLOYMENTS[@]}"; do
    v="$(kc mgmt -n flux-system get deploy "$d" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/version}' 2>/dev/null)"
    [[ "$v" == "$FLUX_VERSION" ]] || return 1
  done
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need kubectl flux
  local d
  if flux_at_pin; then
    unchanged "Flux controllers at $FLUX_VERSION"
  else
    [[ "$(flux --version)" == *"${FLUX_VERSION#v}"* ]] ||
      die "the flux CLI is '$(flux --version)', pinned $FLUX_VERSION (its embedded manifests are what gets installed)"
    flux install --kubeconfig "$(kubeconfig_path mgmt)" >/dev/null
    changed "Flux $FLUX_VERSION installed"
  fi
  for d in "${FLUX_DEPLOYMENTS[@]}"; do
    kc mgmt -n flux-system rollout status "deploy/$d" --timeout="${T_ROLLOUT}s" >/dev/null ||
      die "flux-system/$d not rolled out within ${T_ROLLOUT}s"
  done
  kc mgmt -n "$FLEET_NAMESPACE" get configmap klu-vars >/dev/null 2>&1 ||
    die "ConfigMap $FLEET_NAMESPACE/klu-vars missing: run bootstrap/vars-sync.sh first"
  kapply mgmt -k "$KLU_ROOT/clusters/local/mgmt/flux"
}

main "$@"
