#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/mgmt.sh

Ensures the kind management cluster '$MGMT_CLUSTER' from config/kind/mgmt.yaml and writes its
kubeconfig to .secrets/kubeconfigs/mgmt. ~/.kube is never touched.
EOF
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need docker kind kubectl
  network_exists || die "docker network $DOCKER_NETWORK missing: run bootstrap/network.sh"
  ensure_private_dir "$SECRETS_DIR" "$KUBECONFIG_DIR"
  mkdir -p "$STATE_DIR"

  local kubeconfig rendered
  kubeconfig="$(kubeconfig_path mgmt)"
  if mgmt_exists; then
    kind export kubeconfig --name "$MGMT_CLUSTER" --kubeconfig "$kubeconfig" >/dev/null
    unchanged "kind cluster $MGMT_CLUSTER"
  else
    rendered="$STATE_DIR/kind-mgmt.yaml"
    sed "s#__KLU_ROOT__#$KLU_ROOT#g" "$KLU_ROOT/config/kind/mgmt.yaml" >"$rendered"
    printf '%s\n' "$MGMT_CLUSTER" >"$STATE_DIR/mgmt-created"
    kind create cluster --name "$MGMT_CLUSTER" --config "$rendered" --kubeconfig "$kubeconfig" --wait "${T_NODE}s"
    changed "kind cluster $MGMT_CLUSTER created"
  fi
  chmod 600 "$kubeconfig"
  kc mgmt wait --for=condition=Ready node --all --timeout="${T_NODE}s" >/dev/null ||
    die "node of $MGMT_CLUSTER not Ready within ${T_NODE}s"
}

main "$@"
