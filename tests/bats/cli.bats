#!/usr/bin/env bats

load helpers

setup() { setup_shims; }

@test "every bootstrap script prints usage for --help without calling a tool" {
  local script
  for script in "$REPO"/bootstrap/*.sh; do
    : >"$SHIM_LOG"
    run bash "$script" --help
    [ "$status" -eq 0 ] || { echo "$script exited $status"; return 1; }
    [[ "$output" == *"usage: bootstrap/$(basename "$script")"* ]] || { echo "$script printed no usage"; return 1; }
    [ ! -s "$SHIM_LOG" ] || { echo "$script called: $(cat "$SHIM_LOG")"; return 1; }
  done
}

@test "up.sh rejects a phase outside 0..5 before touching anything" {
  run bash "$REPO/bootstrap/up.sh" --phase 9
  [ "$status" -ne 0 ]
  [ ! -s "$SHIM_LOG" ]
  [[ "$output" == *"phase must be 0..5"* ]]
}

@test "up.sh rejects an unknown LB_MODE" {
  LB_MODE=ospf run bash "$REPO/bootstrap/up.sh" --phase 1
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"LB_MODE must be bgp or l2"* ]]
}

@test "up.sh refuses to switch LB_MODE on a fleet built with the other mode" {
  mkdir -p "$KLU_STATE_DIR"
  echo bgp >"$KLU_STATE_DIR/lb-mode"
  LB_MODE=l2 run bash "$REPO/bootstrap/up.sh" --phase 2
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"built with LB_MODE=bgp"* ]]
}

@test "up.sh refuses to switch ROUTING_MODE on a fleet built with the other mode" {
  mkdir -p "$KLU_STATE_DIR"
  echo native >"$KLU_STATE_DIR/routing-mode"
  ROUTING_MODE=vxlan run bash "$REPO/bootstrap/up.sh" --phase 2
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"built with ROUTING_MODE=native"* ]]
}

@test "up.sh rejects native routing with l2 LoadBalancers" {
  LB_MODE=l2 ROUTING_MODE=native run bash "$REPO/bootstrap/up.sh" --phase 1
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"ROUTING_MODE=native needs LB_MODE=bgp"* ]]
}

@test "up.sh rejects a cluster that config/klu.env does not define" {
  run bash "$REPO/bootstrap/up.sh" --clusters "workload-01 nosuch"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"ENABLED_CLUSTERS names 'nosuch'"* ]]
}

@test "up.sh refuses to drop shared-services from a fleet that runs Vault" {
  mkdir -p "$KLU_STATE_DIR"
  echo 3 >"$KLU_STATE_DIR/phase"
  ENABLED_CLUSTERS=workload-01 run bash "$REPO/bootstrap/up.sh"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"phases 3-5 need shared-services"* ]]
}

@test "vault-onboard.sh rejects a cluster that is not in the address plan" {
  run bash "$REPO/bootstrap/vault-onboard.sh" nosuch
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"unknown cluster 'nosuch'"* ]]
}

@test "vars-sync.sh needs a phase on the first run" {
  run bash "$REPO/bootstrap/vars-sync.sh"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"use --phase 0..5"* ]]
}

@test "verify.sh rejects an unknown argument" {
  run bash "$REPO/bootstrap/verify.sh" phase7
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown argument 'phase7'"* ]]
}

@test "host-routes.sh show prints the route command and reports it absent" {
  run bash "$REPO/bootstrap/host-routes.sh" show
  [ "$status" -eq 0 ]
  [[ "$output" == *"sudo ip route replace 10.251.0.0/16 via 10.250.128.3"* ]]
  [[ "$output" == *"absent"* ]]
  [ -z "$(mutations)" ]
}

@test "host-routes.sh apply without confirmation changes nothing" {
  run bash "$REPO/bootstrap/host-routes.sh" apply </dev/null
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"host route not applied"* ]]
}

@test "down.sh does nothing when the docker daemon is unreachable" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker info"*) return 1 ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/down.sh"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"nothing removed"* ]]
}
