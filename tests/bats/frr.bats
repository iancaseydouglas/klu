#!/usr/bin/env bats

load helpers

setup() { setup_shims; }

@test "frr.sh creates the router with its address, capabilities and config" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker network inspect"*) return 0 ;;
    "docker create"*) touch "$SHIM_TMP/created" ;;
    "docker container inspect"*".State.Status"*) [[ -f "$SHIM_TMP/created" ]] && echo running ;;
    "docker container inspect"*) [[ -f "$SHIM_TMP/created" ]] ;;
    "docker exec klu-frr vtysh"*) echo '{}' ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/frr.sh"
  [ "$status" -eq 0 ]
  logged "--network kind --ip 10.250.128.3 --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SYS_ADMIN --sysctl net.ipv4.ip_forward=1"
  logged "docker cp $REPO/config/frr/frr.conf klu-frr:/etc/frr/frr.conf"
  logged "docker cp $REPO/config/frr/daemons klu-frr:/etc/frr/daemons"
  logged "docker start klu-frr"
  [[ "$output" == *"changed: container klu-frr created"* ]]
}

@test "frr.sh leaves a running router with an unchanged config alone" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker container inspect"*".State.Status"*) echo running ;;
    "docker container inspect"*".Config.Labels"*) echo true ;;
    "docker exec klu-frr md5sum"*) md5sum "$REPO/config/frr/frr.conf" ;;
    "docker exec klu-frr vtysh"*) echo '{}' ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/frr.sh"
  [ "$status" -eq 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"unchanged: container klu-frr"* ]]
}

@test "frr.sh copies an edited config in and restarts the router" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker container inspect"*".State.Status"*) echo running ;;
    "docker container inspect"*".Config.Labels"*) echo true ;;
    "docker exec klu-frr md5sum"*) echo "00000000000000000000000000000000  /etc/frr/frr.conf" ;;
    "docker exec klu-frr vtysh"*) echo '{}' ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/frr.sh"
  [ "$status" -eq 0 ]
  logged "docker restart klu-frr"
}

@test "frr.sh refuses a container of that name it did not label" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "docker container inspect"*".Config.Labels"*) echo "" ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/frr.sh"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"exists without label io.klu.managed=true"* ]]
}
