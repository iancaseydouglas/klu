#!/usr/bin/env bats

load helpers

setup() { setup_shims; }

@test "capi.sh initialises the four providers at the pinned version" {
  run bash "$REPO/bootstrap/capi.sh"
  [ "$status" -eq 0 ]
  logged "clusterctl init --kubeconfig $KLU_SECRETS_DIR/kubeconfigs/mgmt --core cluster-api:v1.14.5 --bootstrap kubeadm:v1.14.5 --control-plane kubeadm:v1.14.5 --infrastructure docker:v1.14.5"
  logged "rollout status deploy/capd-controller-manager"
  [[ "$output" == *"changed: Cluster API v1.14.5 installed"* ]]
}

@test "capi.sh does not run clusterctl again when the providers are at the pin" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "kubectl"*"get providers.clusterctl.cluster.x-k8s.io"*) printf 'v1.14.5\nv1.14.5\nv1.14.5\nv1.14.5\n' ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/capi.sh"
  [ "$status" -eq 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"unchanged: Cluster API providers at v1.14.5"* ]]
}

@test "capi.sh refuses providers at another version and names the pin" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "kubectl"*"get providers.clusterctl.cluster.x-k8s.io"*) printf 'v1.13.0\n' ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/capi.sh"
  [ "$status" -ne 0 ]
  [ -z "$(mutations)" ]
  [[ "$output" == *"pinned v1.14.5"* ]]
}

@test "capi.sh fails when clusterctl init fails" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "clusterctl init"*) return 1 ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/capi.sh"
  [ "$status" -ne 0 ]
  [[ "$output" != *"installed"* ]]
}

@test "capi.sh names the deployment that did not roll out" {
  cat >"$SHIM_RESPOND" <<'EOF2'
respond() {
  case "$*" in
    "kubectl"*"rollout status deploy/capd-controller-manager"*) return 1 ;;
  esac
}
EOF2
  run bash "$REPO/bootstrap/capi.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"capd-system/capd-controller-manager not rolled out"* ]]
}
