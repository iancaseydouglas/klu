#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/frr.sh

Ensures the FRR router container '$FRR_NAME' (AS $FRR_ASN) at $FRR_IP on network '$DOCKER_NETWORK'
with config/frr/frr.conf and config/frr/daemons. An edited frr.conf is copied in and
FRR is restarted; an unchanged one leaves the container alone.
EOF
}

frr_answers() {
  [[ "$(container_state "$FRR_NAME")" == running ]] || return 1
  [[ -n "$(docker exec "$FRR_NAME" vtysh -c 'show bgp summary json' 2>/dev/null)" ]]
}

frr_conf_matches() {
  local live repo
  live="$(docker exec "$FRR_NAME" md5sum /etc/frr/frr.conf 2>/dev/null | cut -d' ' -f1)"
  repo="$(md5sum "$KLU_ROOT/config/frr/frr.conf" | cut -d' ' -f1)"
  [[ -n "$live" && "$live" == "$repo" ]]
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need docker
  network_exists || die "docker network $DOCKER_NETWORK missing: run bootstrap/network.sh"

  if container_exists "$FRR_NAME"; then
    container_is_ours "$FRR_NAME" || die "container '$FRR_NAME' exists without label $KLU_LABEL_KEY=$KLU_LABEL_VALUE"
    if [[ "$(container_state "$FRR_NAME")" != running ]]; then
      docker start "$FRR_NAME" >/dev/null
      changed "container $FRR_NAME started"
    elif frr_conf_matches; then
      unchanged "container $FRR_NAME"
    else
      docker cp "$KLU_ROOT/config/frr/frr.conf" "$FRR_NAME:/etc/frr/frr.conf"
      docker restart "$FRR_NAME" >/dev/null
      changed "container $FRR_NAME restarted with the edited frr.conf"
    fi
  else
    docker create --name "$FRR_NAME" \
      --label "$KLU_LABEL_KEY=$KLU_LABEL_VALUE" \
      --network "$DOCKER_NETWORK" --ip "$FRR_IP" \
      --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SYS_ADMIN \
      --sysctl net.ipv4.ip_forward=1 \
      --sysctl net.ipv4.conf.all.send_redirects=0 \
      --sysctl net.ipv4.conf.default.send_redirects=0 \
      "$FRR_IMAGE" >/dev/null
    docker cp "$KLU_ROOT/config/frr/frr.conf" "$FRR_NAME:/etc/frr/frr.conf"
    docker cp "$KLU_ROOT/config/frr/daemons" "$FRR_NAME:/etc/frr/daemons"
    docker start "$FRR_NAME" >/dev/null
    changed "container $FRR_NAME created ($FRR_IP, AS $FRR_ASN)"
  fi

  wait_until "$FRR_NAME running and vtysh answering" "$T_SHORT" 2 frr_answers ||
    die "FRR did not answer 'vtysh -c show bgp summary' within ${T_SHORT}s (docker logs $FRR_NAME)"
  if ! docker exec "$FRR_NAME" sysctl -w net.ipv4.conf.eth0.send_redirects=0 >/dev/null 2>&1; then
    warn "could not set send_redirects=0 on $FRR_NAME eth0; FRR may send ICMP redirects for forwarded LB traffic"
  fi
}

main "$@"
