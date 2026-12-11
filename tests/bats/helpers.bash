# Shared setup for the script tests: PATH-shimmed tools that record their argv and answer from a
# per-test respond() function, plus private state and secrets directories.

setup_shims() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
  SHIM_DIR="$BATS_TEST_TMPDIR/shims"
  SHIM_LOG="$BATS_TEST_TMPDIR/argv.log"
  SHIM_RESPOND="$BATS_TEST_TMPDIR/respond.bash"
  SHIM_TMP="$BATS_TEST_TMPDIR"
  mkdir -p "$SHIM_DIR"
  : >"$SHIM_LOG"
  local tool
  for tool in docker kubectl kind flux clusterctl vault helm cilium sudo ip; do
    cat >"$SHIM_DIR/$tool" <<'SHIM'
#!/usr/bin/env bash
tool="$(basename "$0")"
printf '%s %s\n' "$tool" "$*" >>"$SHIM_LOG"
if [[ -f "$SHIM_RESPOND" ]]; then
  # shellcheck source=/dev/null
  source "$SHIM_RESPOND"
  respond "$tool" "$@"
fi
SHIM
    chmod +x "$SHIM_DIR/$tool"
  done
  export REPO SHIM_LOG SHIM_RESPOND SHIM_TMP
  export KLU_BIN_DIR="$SHIM_DIR"
  export KLU_STATE_DIR="$BATS_TEST_TMPDIR/.state"
  export KLU_SECRETS_DIR="$BATS_TEST_TMPDIR/.secrets"
  export PATH="$SHIM_DIR:$PATH"
  unset LB_MODE SUDO_OK HOST_ROUTES ROUTING_MODE ENABLED_CLUSTERS UP_PHASE CLUSTERS
}

# mutations: the recorded commands that change state
mutations() {
  grep -E '^(docker (network create|volume create|create|start|restart|rm|cp)|kind (create|delete)|clusterctl init|flux (install|push|tag)|sudo |kubectl .* (apply|create|delete|patch|annotate) )' "$SHIM_LOG" || true # grep exits 1 when nothing mutating was recorded, which is what most tests assert
}

logged() { grep -qF -- "$1" "$SHIM_LOG"; }
