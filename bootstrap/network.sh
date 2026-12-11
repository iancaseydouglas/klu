#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/network.sh

Ensures the docker network '$DOCKER_NETWORK' ($BRIDGE_SUBNET, gateway $BRIDGE_GATEWAY,
dynamic range $BRIDGE_IP_RANGE). An existing network with the same subnet is adopted;
a different subnet is an error because kind and CAPD use the network by name.
EOF
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need docker
  local subnets range
  if network_exists; then
    subnets="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$DOCKER_NETWORK")"
    [[ "$subnets" == "$BRIDGE_SUBNET " ]] ||
      die "docker network '$DOCKER_NETWORK' exists with subnet '${subnets% }', expected $BRIDGE_SUBNET; remove it once empty: docker network rm $DOCKER_NETWORK"
    range="$(docker network inspect -f '{{range .IPAM.Config}}{{.IPRange}}{{end}}' "$DOCKER_NETWORK")"
    [[ "$range" == "$BRIDGE_IP_RANGE" ]] ||
      die "docker network '$DOCKER_NETWORK' has ip-range '${range:-none}', expected $BRIDGE_IP_RANGE; dynamic node IPs could collide with $ZOT_IP and $FRR_IP"
    if network_is_ours; then
      unchanged "docker network $DOCKER_NETWORK"
    else
      unchanged "docker network $DOCKER_NETWORK (adopted, not labelled $KLU_LABEL_KEY; down.sh will leave it)"
    fi
    return 0
  fi
  docker network create --driver bridge \
    --subnet "$BRIDGE_SUBNET" --gateway "$BRIDGE_GATEWAY" --ip-range "$BRIDGE_IP_RANGE" \
    --label "$KLU_LABEL_KEY=$KLU_LABEL_VALUE" "$DOCKER_NETWORK" >/dev/null
  changed "docker network $DOCKER_NETWORK created ($BRIDGE_SUBNET, dynamic range $BRIDGE_IP_RANGE)"
}

main "$@"
