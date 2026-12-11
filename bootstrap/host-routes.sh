#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/host-routes.sh show|apply|remove

  show     print the WSL host route to the LoadBalancer range and whether it is present
  apply    sudo ip route replace $LB_BGP_SUPERNET via $FRR_IP
  remove   sudo ip route del $LB_BGP_SUPERNET via $FRR_IP

Only meaningful with LB_MODE=bgp; in l2 mode the pools are inside the bridge subnet.
apply and remove print the command and run it only with SUDO_OK=1 or an interactive y.
A successful apply is recorded in .state/host-route so that down.sh removes it again.
EOF
}

route_exists() { grep -qF "via $FRR_IP" <<<"$(ip -4 route show "$LB_BGP_SUPERNET")"; }

main() {
  local cmd="${1:-}"
  need ip
  case "$cmd" in
    -h | --help) usage ;;
    show)
      printf 'sudo ip route replace %s via %s\n' "$LB_BGP_SUPERNET" "$FRR_IP"
      if route_exists; then echo "present"; else echo "absent"; fi
      ;;
    apply)
      [[ "$LB_MODE" == bgp ]] || die "LB_MODE=$LB_MODE: no host route is needed"
      if route_exists; then
        unchanged "host route $LB_BGP_SUPERNET via $FRR_IP"
        return 0
      fi
      confirm_sudo "ip route replace $LB_BGP_SUPERNET via $FRR_IP" || die "host route not applied"
      sudo ip route replace "$LB_BGP_SUPERNET" via "$FRR_IP"
      mkdir -p "$STATE_DIR"
      printf '%s via %s\n' "$LB_BGP_SUPERNET" "$FRR_IP" >"$STATE_DIR/host-route"
      changed "host route $LB_BGP_SUPERNET via $FRR_IP added"
      ;;
    remove)
      if ! route_exists; then
        unchanged "host route $LB_BGP_SUPERNET via $FRR_IP absent"
        rm -f -- "$STATE_DIR/host-route"
        return 0
      fi
      confirm_sudo "ip route del $LB_BGP_SUPERNET via $FRR_IP" ||
        die "host route not removed; remove it with: sudo ip route del $LB_BGP_SUPERNET via $FRR_IP"
      sudo ip route del "$LB_BGP_SUPERNET" via "$FRR_IP"
      rm -f -- "$STATE_DIR/host-route"
      changed "host route $LB_BGP_SUPERNET via $FRR_IP removed"
      ;;
    *)
      usage >&2
      return 2
      ;;
  esac
}

main "$@"
