#!/usr/bin/env bash
# Sourced by every bootstrap script after `set -euo pipefail` and IFS are set.

KLU_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck disable=SC2034 # used by the scripts that source this file
BOOTSTRAP_DIR="$KLU_ROOT/bootstrap"
SECRETS_DIR="${KLU_SECRETS_DIR:-$KLU_ROOT/.secrets}"
STATE_DIR="${KLU_STATE_DIR:-$KLU_ROOT/.state}"
# shellcheck disable=SC2034 # used by the scripts that source this file
CACHE_DIR="$KLU_ROOT/.cache"
KUBECONFIG_DIR="$SECRETS_DIR/kubeconfigs"

_klu_env_lb_mode="${LB_MODE:-}"
# shellcheck source=../../config/klu.env
source "$KLU_ROOT/config/klu.env"
# shellcheck source=../../config/versions.env
source "$KLU_ROOT/config/versions.env"
if [[ -f "$SECRETS_DIR/.env.local" ]]; then
  # shellcheck source=/dev/null
  source "$SECRETS_DIR/.env.local"
fi
LB_MODE="${_klu_env_lb_mode:-$LB_MODE}"
unset _klu_env_lb_mode

PATH="${KLU_BIN_DIR:-$KLU_ROOT/.bin}:$PATH"
export PATH

T_NODE="${T_NODE:-600}"
T_ROLLOUT="${T_ROLLOUT:-600}"
T_CLUSTER="${T_CLUSTER:-900}"
T_FLUX="${T_FLUX:-1200}"
T_SHORT="${T_SHORT:-120}"

log() { printf 'INFO: %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}
changed() { printf 'changed: %s\n' "$*"; }
unchanged() { printf 'unchanged: %s\n' "$*"; }

need() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || die "required tool '$t' not found (make preflight lists the pinned downloads)"
  done
}

KLU_TMP=()
mktmp() {
  local f
  f="$(mktemp)"
  KLU_TMP+=("$f")
  printf '%s\n' "$f"
}
mktmpdir() {
  local d
  d="$(mktemp -d)"
  KLU_TMP+=("$d")
  printf '%s\n' "$d"
}
klu_cleanup() {
  local f
  for f in "${KLU_TMP[@]+"${KLU_TMP[@]}"}"; do
    [[ -n "$f" && -e "$f" ]] && rm -rf -- "$f"
  done
  return 0
}
trap klu_cleanup EXIT

# wait_until <description> <timeout_s> <interval_s> <cmd...>
wait_until() {
  local desc=$1 timeout=$2 interval=$3
  shift 3
  local deadline=$((SECONDS + timeout))
  while true; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    if ((SECONDS >= deadline)); then
      warn "timed out after ${timeout}s waiting for: ${desc}"
      return 1
    fi
    sleep "$interval"
  done
}

valid_mode() { [[ "$1" == bgp || "$1" == l2 ]]; }
valid_phase() { [[ "$1" =~ ^[1-5]$ ]]; }

# cluster_list [phase]: clusters present in that phase (default: all)
cluster_list() {
  local list="$CLUSTERS" c
  [[ "${1:-5}" == 1 ]] && list="$PHASE1_CLUSTERS"
  local IFS=' '
  for c in $list; do printf '%s\n' "$c"; done
}

is_cluster() { cluster_list | grep -qxF -- "$1"; }

# cluster_var workload-01 POD_CIDR -> $WORKLOAD_01_POD_CIDR
cluster_var() {
  local key="${1^^}"
  key="${key//-/_}_$2"
  [[ -n "${!key+x}" ]] || die "config/klu.env has no ${key}"
  printf '%s\n' "${!key}"
}

# cluster_lb_var workload-01 POOL|MESH_IP|ECHO_IP, for the current LB_MODE
cluster_lb_var() { cluster_var "$1" "${LB_MODE^^}_$2"; }

# lb_var VAULT_IP|VM_IP|GRAFANA_IP, for the current LB_MODE
lb_var() {
  local key="${LB_MODE^^}_$1"
  [[ -n "${!key+x}" ]] || die "config/klu.env has no ${key}"
  printf '%s\n' "${!key}"
}

current_phase() {
  if [[ -f "$STATE_DIR/phase" ]]; then cat "$STATE_DIR/phase"; else printf '0\n'; fi
}

kubeconfig_path() { printf '%s/%s\n' "$KUBECONFIG_DIR" "$1"; }

# kc <mgmt|cluster> <kubectl args...>: always an explicit kubeconfig, never ~/.kube
kc() {
  local target=$1
  shift
  kubectl --kubeconfig "$(kubeconfig_path "$target")" "$@"
}

ensure_private_dir() {
  local d
  for d in "$@"; do
    mkdir -p "$d"
    chmod 700 "$d"
  done
}

container_exists() { docker container inspect "$1" >/dev/null 2>&1; }
container_state() { docker container inspect -f '{{.State.Status}}' "$1" 2>/dev/null; }
container_ip() {
  docker container inspect -f "{{(index .NetworkSettings.Networks \"$DOCKER_NETWORK\").IPAddress}}" "$1"
}
container_is_ours() {
  [[ "$(docker container inspect -f "{{index .Config.Labels \"$KLU_LABEL_KEY\"}}" "$1" 2>/dev/null)" == "$KLU_LABEL_VALUE" ]]
}
network_exists() { docker network inspect "$DOCKER_NETWORK" >/dev/null 2>&1; }
network_is_ours() {
  [[ "$(docker network inspect -f "{{index .Labels \"$KLU_LABEL_KEY\"}}" "$DOCKER_NETWORK" 2>/dev/null)" == "$KLU_LABEL_VALUE" ]]
}
mgmt_exists() { kind get clusters 2>/dev/null | grep -qxF -- "$MGMT_CLUSTER"; }
mgmt_node_ip() { container_ip "$MGMT_CLUSTER-control-plane"; }

node_names() { kc "$1" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; }

# kapply <mgmt|cluster> <kubectl apply args...>: apply and report changed/unchanged per object
kapply() {
  local target=$1 line
  shift
  kc "$target" apply "$@" | while IFS= read -r line; do
    case "$line" in
      *" unchanged") unchanged "$line" ;;
      *) changed "$line" ;;
    esac
  done
}

# vault_exec <mgmt|cluster> <namespace> <pod> <token-json> <jq-expr> <vault args...>
# The token goes to the pod on stdin, never through argv; the rest of stdin is passed to vault.
vault_exec() {
  local target=$1 ns=$2 pod=$3 file=$4 expr=$5
  shift 5
  [[ -r "$file" ]] || die "missing $file"
  {
    jq -er "$expr" "$file"
    cat
  } | kc "$target" -n "$ns" exec -i "$pod" -c vault -- \
    sh -c 'IFS= read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault "$@"' vault "$@"
}
vault_ha() { vault_exec shared-services vault vault-0 "$SECRETS_DIR/vault/init.json" .root_token "$@" </dev/null; }
vault_ha_stdin() { vault_exec shared-services vault vault-0 "$SECRETS_DIR/vault/init.json" .root_token "$@"; }
vault_transit() { vault_exec mgmt vault-transit vault-transit-0 "$SECRETS_DIR/transit/init.json" .root_token "$@" </dev/null; }
vault_transit_stdin() { vault_exec mgmt vault-transit vault-transit-0 "$SECRETS_DIR/transit/init.json" .root_token "$@"; }

# confirm_sudo <command text>: proceeds only with SUDO_OK=1 or an interactive "y"
confirm_sudo() {
  local reply
  printf 'About to run with sudo: %s\n' "$*"
  [[ "${SUDO_OK:-}" == 1 ]] && return 0
  if [[ -t 0 ]]; then
    read -r -p 'Run it? [y/N] ' reply
    [[ "$reply" == y || "$reply" == Y ]] && return 0
    return 1
  fi
  warn "not confirmed: set SUDO_OK=1 or run interactively"
  return 1
}

# help_requested "$@": true when the first argument asks for help
help_requested() { [[ "${1:-}" == -h || "${1:-}" == --help ]]; }
