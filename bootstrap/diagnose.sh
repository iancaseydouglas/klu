#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

# shellcheck disable=SC2153 # KORB_DIR comes from config/klu.env
KORB_ROOT="$(cd "$KLU_ROOT" && cd "$KORB_DIR" 2>/dev/null && pwd -P)" || KORB_ROOT=""
KORB_STATE="$STATE_DIR/korb"

usage() {
  cat <<EOF
usage: bootstrap/diagnose.sh [mgmt|<cluster>] [korb diagnose options...]

Runs korb (read-only) against the control cluster and every enabled cluster, or against the one
named. korb is taken from KORB_BIN, else <KORB_DIR>/.venv/bin/korb, else PATH; KORB_DIR is
'$KORB_DIR' (config/klu.env). The korb.json and one values file per cluster are generated under
.state/korb/ and point at the kubeconfigs in .secrets/kubeconfigs/. Layers: korb's builtin and
fleet layers, then korb/layers/klu of this repository.
EOF
}

korb_bin() {
  if [[ -n "${KORB_BIN:-}" ]]; then
    printf '%s\n' "$KORB_BIN"
  elif [[ -n "$KORB_ROOT" && -x "$KORB_ROOT/.venv/bin/korb" ]]; then
    printf '%s\n' "$KORB_ROOT/.venv/bin/korb"
  else
    command -v korb
  fi
}

write_config() {
  local c
  mkdir -p "$KORB_STATE/values"
  rm -f -- "$KORB_STATE"/values/*.json
  jq -n --arg builtin "$KORB_ROOT/examples/layers/builtin" --arg fleet "$KORB_ROOT/examples/layers/fleet" \
    --arg klu "$KLU_ROOT/korb/layers/klu" \
    '{schema_version: "1", layers: [$builtin, $fleet, $klu], values: "values", cache_dir: "cache"}' >"$KORB_STATE/korb.json"
  for c in "$@"; do
    jq -n --arg kubeconfig "$(kubeconfig_path "$c")" --arg notes "klu cluster $c" \
      '{schema_version: "1", kubeconfig: $kubeconfig, notes: $notes}' >"$KORB_STATE/values/$c.json"
  done
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  local only="" bin c rc=0 targets=()
  if (($# > 0)) && [[ "$1" != -* ]]; then
    only=$1
    shift
    [[ "$only" == mgmt ]] || is_cluster "$only" || die "unknown cluster '$only' (mgmt or one of: $CLUSTERS)"
  fi
  need jq
  [[ -n "$KORB_ROOT" && -d "$KORB_ROOT/examples/layers/fleet" ]] ||
    die "no korb checkout with a fleet layer at KORB_DIR='$KORB_DIR' (config/klu.env)"
  bin="$(korb_bin)" || die "korb not found: set KORB_BIN, or run 'make venv' in $KORB_ROOT"
  if [[ -n "$only" ]]; then
    targets=("$only")
  else
    targets=(mgmt)
    while IFS= read -r c; do targets+=("$c"); done < <(cluster_list "$(current_phase)")
  fi
  for c in "${targets[@]}"; do
    [[ -f "$(kubeconfig_path "$c")" ]] || die "no kubeconfig for $c (.secrets/kubeconfigs/$c): run make up"
  done
  write_config "${targets[@]}"
  for c in "${targets[@]}"; do
    printf '\n== %s\n' "$c"
    "$bin" diagnose --config "$KORB_STATE/korb.json" --cluster "$c" "$@" || rc=1
  done
  return "$rc"
}

main "$@"
