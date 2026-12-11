#!/usr/bin/env bats

load helpers

setup() { setup_shims; }

@test "network.sh creates the network with the address plan when it is absent" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker network inspect"*) return 1 ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/network.sh"
  [ "$status" -eq 0 ]
  logged "docker network create --driver bridge --subnet 10.250.0.0/16 --gateway 10.250.0.1 --ip-range 10.250.0.0/17 --label io.klu.managed=true kind"
  [[ "$output" == *"changed: docker network kind created"* ]]
}

@test "network.sh issues no mutating command when the network already matches" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    *".Subnet"*) echo "10.250.0.0/16 " ;;
    *".IPRange"*) echo "10.250.0.0/17" ;;
    *".Labels"*) echo "true" ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/network.sh"
  [ "$status" -eq 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"unchanged: docker network kind"* ]]
}

@test "network.sh refuses an existing network with another subnet and names the expected one" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    *".Subnet"*) echo "172.18.0.0/16 " ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/network.sh"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"expected 10.250.0.0/16"* ]]
}

@test "network.sh fails when docker cannot create the network" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker network inspect"*) return 1 ;;
    "docker network create"*) return 125 ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/network.sh"
  [ "$status" -ne 0 ]
  [[ "$output" != *"changed:"* ]]
}
