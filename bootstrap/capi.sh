#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/capi.sh

Installs Cluster API $CAPI_VERSION (core, kubeadm bootstrap, kubeadm control plane, docker
infrastructure) into '$MGMT_CLUSTER' with clusterctl and waits for the controllers.
EOF
}

CAPI_DEPLOYMENTS=(
  capi-system/capi-controller-manager
  capi-kubeadm-bootstrap-system/capi-kubeadm-bootstrap-controller-manager
  capi-kubeadm-control-plane-system/capi-kubeadm-control-plane-controller-manager
  capd-system/capd-controller-manager
)

installed_version() {
  kc mgmt get providers.clusterctl.cluster.x-k8s.io -A \
    -o jsonpath='{range .items[*]}{.version}{"\n"}{end}' 2>/dev/null | sort -u
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need kubectl clusterctl
  local have d
  have="$(installed_version)"
  if [[ "$have" == "$CAPI_VERSION" ]]; then
    unchanged "Cluster API providers at $CAPI_VERSION"
  elif [[ -n "$have" ]]; then
    die "Cluster API providers already installed at '${have//$'\n'/ }', pinned $CAPI_VERSION; upgrades are out of scope, rebuild with make down"
  else
    CLUSTER_TOPOLOGY=true clusterctl init --kubeconfig "$(kubeconfig_path mgmt)" \
      --core "cluster-api:$CAPI_VERSION" \
      --bootstrap "kubeadm:$CAPI_VERSION" \
      --control-plane "kubeadm:$CAPI_VERSION" \
      --infrastructure "docker:$CAPI_VERSION"
    changed "Cluster API $CAPI_VERSION installed"
  fi
  for d in "${CAPI_DEPLOYMENTS[@]}"; do
    kc mgmt -n "${d%%/*}" rollout status "deploy/${d##*/}" --timeout="${T_ROLLOUT}s" >/dev/null ||
      die "deployment $d not rolled out within ${T_ROLLOUT}s"
  done
}

main "$@"
