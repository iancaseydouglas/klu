#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<'EOF'
usage: bootstrap/preflight.sh

Read-only host checks (SPEC 3.5). Installs nothing, changes nothing. Prints one line per
check (PASS/FAIL/WARN/INFO) and exits non-zero if any check failed.

Environment:
  MIN_MEM_GIB   required MemAvailable in GiB (default from config/klu.env)
  MIN_DISK_GB   required free space on Docker's data root in GB (default from config/klu.env)

Runs on WSL2 and on native Linux (Debian and derivatives); the .wslconfig checks apply to WSL2 only.
EOF
}

WSL=0
FAILS=0
DOCKER_OK=0

pass() { printf 'PASS: %s\n' "$*"; }
info() { printf 'INFO: %s\n' "$*"; }
warnc() { printf 'WARN: %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*"
  FAILS=$((FAILS + 1))
}

KERNEL_OPTIONS=(BPF BPF_SYSCALL BPF_JIT NET_CLS_BPF NET_CLS_ACT NET_SCH_INGRESS CGROUP_BPF CRYPTO_SHA1 VXLAN FIB_RULES
  NETFILTER_XT_SET IP_SET IP_SET_HASH_IP NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_TARGET_CT NETFILTER_XT_MATCH_MARK
  NETFILTER_XT_MATCH_SOCKET NETFILTER_XT_TARGET_TPROXY NETFILTER_XT_TARGET_MARK)
declare -A KERNEL_MODULE=(
  [NET_CLS_BPF]=cls_bpf [NET_SCH_INGRESS]=sch_ingress [CRYPTO_SHA1]=sha1_generic [VXLAN]=vxlan
  [NETFILTER_XT_SET]=xt_set [IP_SET]=ip_set [IP_SET_HASH_IP]=ip_set_hash_ip [NETFILTER_XT_MATCH_COMMENT]=xt_comment
  [NETFILTER_XT_TARGET_CT]=xt_CT [NETFILTER_XT_MATCH_MARK]=xt_mark [NETFILTER_XT_MATCH_SOCKET]=xt_socket
  [NETFILTER_XT_TARGET_TPROXY]=xt_TPROXY [NETFILTER_XT_TARGET_MARK]=xt_mark
)

version_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]; }

check_host() {
  local rel os=""
  rel="$(cat /proc/sys/kernel/osrelease)"
  if grep -qi microsoft <<<"$rel"; then
    WSL=1
    pass "WSL2 kernel ($rel)"
  else
    [[ -r /etc/os-release ]] && os="$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release)"
    pass "native Linux kernel $rel (${os:-unknown distribution})"
  fi
  if [[ "$(cat /proc/1/comm)" == systemd ]]; then
    pass "systemd is PID 1"
  elif ((WSL == 1)); then
    fail "PID 1 is '$(cat /proc/1/comm)', not systemd: set 'systemd=true' under [boot] in /etc/wsl.conf, then 'wsl --shutdown'"
  else
    warnc "PID 1 is '$(cat /proc/1/comm)', not systemd: make sure the Docker daemon is started some other way"
  fi
}

check_docker() {
  local line os ver
  if ! command -v docker >/dev/null 2>&1; then
    fail "docker not found: install Docker Engine on this host (inside the WSL distro; Docker Desktop is unsupported)"
    return 0
  fi
  if ! line="$(docker info --format '{{.OperatingSystem}}|{{.ServerVersion}}' 2>/dev/null)"; then
    fail "'docker info' failed: the daemon is not reachable (service running? user in the docker group?)"
    return 0
  fi
  DOCKER_OK=1
  IFS='|' read -r os ver <<<"$line"
  info "docker server $ver on '$os'"
  if [[ "$os" == *"Docker Desktop"* ]]; then
    fail "Docker Desktop detected: its VM isolates container IPs from the host, which breaks node routes and direct node IPs"
  else
    pass "engine is not Docker Desktop"
  fi
  mkdir -p "$STATE_DIR"
  docker version >"$STATE_DIR/docker-version.txt" 2>&1 || warnc "could not record 'docker version' in $STATE_DIR/docker-version.txt"
}

check_cgroup() {
  local t
  t="$(stat -fc %T /sys/fs/cgroup)"
  if [[ "$t" == cgroup2fs ]]; then pass "cgroup v2"; else fail "/sys/fs/cgroup is '$t', need cgroup2fs"; fi
}

module_available() {
  local mod=$1
  [[ -d "/sys/module/$mod" ]] && return 0
  grep -qE "^$mod " /proc/modules 2>/dev/null && return 0
  command -v modprobe >/dev/null 2>&1 && modprobe -n "$mod" >/dev/null 2>&1
}

check_kernel() {
  local rel cfg="" src="" opt line missing=0
  rel="$(uname -r)"
  if version_ge "$(cut -d. -f1,2 <<<"$rel")" 5.10; then pass "kernel $rel >= 5.10"; else fail "kernel $rel < 5.10"; fi
  if [[ -r /proc/config.gz ]]; then
    cfg="$(zcat /proc/config.gz)"
    src=/proc/config.gz
  elif [[ -r "/boot/config-$rel" ]]; then
    cfg="$(cat "/boot/config-$rel")"
    src="/boot/config-$rel"
  fi
  if [[ -z "$cfg" ]]; then
    warnc "no kernel config readable (/proc/config.gz, /boot/config-$rel): Cilium kernel options not verified"
    return 0
  fi
  for opt in "${KERNEL_OPTIONS[@]}"; do
    line="$(grep -E "^CONFIG_${opt}=" <<<"$cfg" | head -n1)" || line=""
    case "${line#*=}" in
      y) ;;
      m)
        if [[ -n "${KERNEL_MODULE[$opt]+x}" ]] && module_available "${KERNEL_MODULE[$opt]}"; then
          info "CONFIG_$opt=m, module ${KERNEL_MODULE[$opt]} is loaded or loadable"
        else
          fail "CONFIG_$opt=m and module ${KERNEL_MODULE[$opt]:-unknown} is neither loaded nor loadable: modprobe it (on WSL add it to loadKernelModules= in .wslconfig)"
          missing=$((missing + 1))
        fi
        ;;
      *)
        fail "kernel option CONFIG_$opt is not set (needed by Cilium $CILIUM_VERSION); see README 'custom kernel'"
        missing=$((missing + 1))
        ;;
    esac
  done
  ((missing > 0)) || pass "all ${#KERNEL_OPTIONS[@]} Cilium kernel options present in $src"
  if grep -q '^CONFIG_DEBUG_INFO_BTF=y' <<<"$cfg"; then pass "CONFIG_DEBUG_INFO_BTF=y"; else warnc "CONFIG_DEBUG_INFO_BTF is not =y"; fi
}

check_sysctl() { # key path minimum
  local have
  have="$(cat "$2")"
  if ((have >= $3)); then
    pass "$1=$have (>= $3)"
  else
    fail "$1=$have, need >= $3 (make host-sysctl prints the commands)"
  fi
}

check_resources() {
  local kib root free_kb
  kib="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
  if ((kib >= MIN_MEM_GIB * 1024 * 1024)); then
    pass "MemAvailable $((kib / 1024 / 1024)) GiB (>= $MIN_MEM_GIB)"
  else
    fail "MemAvailable $((kib / 1024 / 1024)) GiB < $MIN_MEM_GIB GiB (on WSL raise memory= in %UserProfile%\\.wslconfig, then 'wsl --shutdown'; fewer ENABLED_CLUSTERS need less)"
  fi
  ((DOCKER_OK == 1)) || return 0
  root="$(docker info --format '{{.DockerRootDir}}')"
  free_kb="$(df -Pk "$root" 2>/dev/null | awk 'NR==2 {print $4}')" || free_kb=""
  [[ -n "$free_kb" ]] || free_kb="$(df -Pk "$(dirname "$root")" | awk 'NR==2 {print $4}')"
  if ((free_kb >= MIN_DISK_GB * 1000 * 1000)); then
    pass "disk free on $root: $((free_kb / 1000000)) GB (>= $MIN_DISK_GB)"
  else
    fail "disk free on $root: $((free_kb / 1000000)) GB < $MIN_DISK_GB GB"
  fi
}

check_wslconfig() {
  local f val
  ((WSL == 1)) || return 0
  f="$(find /mnt/c/Users -maxdepth 2 -name .wslconfig 2>/dev/null | head -n1)" || f=""
  if [[ -z "$f" ]]; then
    warnc "no .wslconfig found under /mnt/c/Users: defaults apply (vmIdleTimeout 60000 ms stops an idle VM); see README"
    return 0
  fi
  val="$(tr -d '\r' <"$f" | sed -n 's/^[[:space:]]*vmIdleTimeout[[:space:]]*=[[:space:]]*\([0-9-]*\).*/\1/p' | head -n1)"
  if [[ -z "$val" ]]; then
    warnc "$f sets no vmIdleTimeout: the default 60000 ms stops an idle VM and the fleet with it"
  elif ((val >= 0 && val < 600000)); then
    warnc "$f has vmIdleTimeout=$val ms, below 10 minutes"
  else
    pass "$f has vmIdleTimeout=$val"
  fi
}

plan_ranges() {
  local c
  printf '%s %s %s %s %s' "$BRIDGE_SUBNET" "$LB_BGP_SUPERNET" "$POD_SUPERNET" "$MGMT_POD_CIDR" "$MGMT_SVC_CIDR"
  while IFS= read -r c; do
    printf ' %s' "$(cluster_var "$c" SVC_CIDR)"
  done < <(defined_clusters)
}

report_collisions() { # label plan against
  local pairs line
  pairs="$(python3 -I "$BOOTSTRAP_DIR/lib/cidr.py" pairs "$2" "$3")" || true # exit 1 means overlaps were found; they are reported below
  if [[ -n "$pairs" ]]; then
    while IFS= read -r line; do fail "address plan collides with $1: $line"; done <<<"$pairs"
  else
    pass "address plan does not intersect $1"
  fi
}

check_collisions() {
  local plan routes bridge="" nets resolvers id
  plan="$(plan_ranges)"
  if ((DOCKER_OK == 1)) && network_exists; then
    bridge="br-$(docker network inspect -f '{{.Id}}' "$DOCKER_NETWORK" | cut -c1-12)"
  fi
  routes="$(ip -4 route | { if [[ -n "$bridge" ]]; then grep -vE " dev $bridge( |\$)"; else cat; fi; } | python3 -I "$BOOTSTRAP_DIR/lib/cidr.py" routes | tr '\n' ' ')" || routes=""
  if [[ -f "$STATE_DIR/host-route" ]]; then
    routes="${routes//${LB_BGP_SUPERNET} /}"
  fi
  report_collisions "a host route" "$plan" "$routes"
  resolvers="$(python3 -I "$BOOTSTRAP_DIR/lib/cidr.py" nameservers </etc/resolv.conf | tr '\n' ' ')"
  report_collisions "a resolver in /etc/resolv.conf" "$plan" "$resolvers"
  ((DOCKER_OK == 1)) || return 0
  nets=""
  while IFS= read -r id; do
    [[ "$(docker network inspect -f '{{.Name}}' "$id")" == "$DOCKER_NETWORK" ]] && continue
    nets="$nets $(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$id")"
  done < <(docker network ls -q)
  report_collisions "another docker network" "$plan" "$nets"
}

lock_line() { awk -v n="$1" '$2 == n {print $3, $5, $6}' "$KLU_ROOT/config/tools.lock"; }

check_tool() { # name version-command...
  local name=$1 pin url sha out
  shift
  IFS=' ' read -r pin url sha <<<"$(lock_line "$name")"
  if ! command -v "$name" >/dev/null 2>&1; then
    fail "$name not found; pinned $pin: $url sha256 $sha (make tools-runtime installs it into .bin/)"
    return 0
  fi
  out="$("$@" 2>&1)" || out=""
  if grep -qF -- "${pin#v}" <<<"$out"; then
    pass "$name $pin"
  else
    fail "$name is not at the pin $pin ($(head -n1 <<<"$out")); pinned download: $url sha256 $sha"
  fi
}

check_binaries() {
  local t
  check_tool kubectl kubectl version --client
  check_tool kind kind version
  check_tool clusterctl clusterctl version -o short
  check_tool flux flux --version
  check_tool helm helm version --short
  check_tool cilium cilium version --client
  check_tool kustomize kustomize version
  check_tool kubeconform kubeconform -v
  check_tool yq yq --version
  for t in jq openssl curl python3 git; do
    if command -v "$t" >/dev/null 2>&1; then pass "$t present"; else fail "$t not found (apt install $t)"; fi
  done
}

check_port() {
  if container_exists "$ZOT_NAME" 2>/dev/null; then
    info "127.0.0.1:$ZOT_PORT is held by $ZOT_NAME"
  elif (exec 3<>"/dev/tcp/127.0.0.1/$ZOT_PORT") 2>/dev/null; then
    fail "127.0.0.1:$ZOT_PORT is in use by something other than $ZOT_NAME"
  else
    pass "127.0.0.1:$ZOT_PORT is free"
  fi
}

report_state() {
  local c
  ((DOCKER_OK == 1)) || return 0
  for c in "$ZOT_NAME" "$FRR_NAME" "$MGMT_CLUSTER-control-plane"; do
    if container_exists "$c"; then info "container $c exists ($(container_state "$c"))"; else info "container $c absent"; fi
  done
  if network_exists; then info "docker network $DOCKER_NETWORK exists"; else info "docker network $DOCKER_NETWORK absent"; fi
  while IFS= read -r c; do
    if container_exists "$c-lb"; then info "cluster $c: load balancer container exists"; else info "cluster $c absent"; fi
  done < <(defined_clusters)
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  check_host
  check_docker
  check_cgroup
  check_kernel
  check_sysctl fs.inotify.max_user_instances /proc/sys/fs/inotify/max_user_instances 2048
  check_sysctl fs.inotify.max_user_watches /proc/sys/fs/inotify/max_user_watches 1048576
  check_sysctl net.ipv4.ip_forward /proc/sys/net/ipv4/ip_forward 1
  check_resources
  check_wslconfig
  check_collisions
  check_binaries
  check_port
  report_state
  if ((FAILS > 0)); then
    printf 'preflight: %d check(s) failed\n' "$FAILS"
    return 1
  fi
  printf 'preflight: all checks passed\n'
}

main "$@"
