#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/down.sh [--clusters-only] [--purge-cache] [--force-names]

Removes what up.sh created, in reverse order: the host route (if recorded), every defined
workload cluster, '$MGMT_CLUSTER', '$FRR_NAME', '$ZOT_NAME', the docker network '$DOCKER_NETWORK'
(only if labelled $KLU_LABEL_KEY=$KLU_LABEL_VALUE and empty) and .state/.

  --clusters-only   delete only the Cluster API clusters; the management cluster, registry,
                    FRR and the Transit Vault stay. 'make up' re-creates them.
  --purge-cache     also remove the registry volume '$ZOT_VOLUME' (kept by default so the next
                    build is fast)
  --force-names     delete '$MGMT_CLUSTER' even if .state/ no longer records that up.sh created it

.secrets/ is kept except for the derived kubeconfigs. No prune command is ever run.
EOF
}

removed=()
already=()
skipped=()

flux_objects() {
  kc mgmt -n "$FLEET_NAMESPACE" get kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io -o name 2>/dev/null
}

remove_cluster_containers() {
  local c id found
  while IFS= read -r c; do
    found=0
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      docker rm -f -v "$id" >/dev/null
      found=1
    done < <(docker ps -aq --filter "label=io.x-k8s.kind.cluster=$c")
    if ((found == 1)); then removed+=("containers of cluster $c"); else already+=("containers of cluster $c"); fi
  done < <(defined_clusters)
}

clusters_only() {
  local o
  mgmt_exists || die "$MGMT_CLUSTER does not exist; use bootstrap/down.sh without --clusters-only"
  kc mgmt -n "$FLEET_NAMESPACE" patch kustomization klu-root --type merge -p '{"spec":{"suspend":true}}' >/dev/null 2>&1 ||
    log "Kustomization klu-root not present"
  while IFS= read -r o; do
    [[ -n "$o" && "$o" != */klu-root ]] || continue
    kc mgmt -n "$FLEET_NAMESPACE" patch "$o" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null
    kc mgmt -n "$FLEET_NAMESPACE" delete "$o" --wait=false >/dev/null
  done < <(flux_objects)
  removed+=("Flux objects below klu-root (klu-root suspended; flux.sh resumes it)")
  if [[ -n "$(kc mgmt -n "$FLEET_NAMESPACE" get clusters.cluster.x-k8s.io -o name 2>/dev/null)" ]]; then
    kc mgmt -n "$FLEET_NAMESPACE" delete clusters.cluster.x-k8s.io --all --timeout="${T_CLUSTER}s" ||
      die "Cluster objects not deleted within ${T_CLUSTER}s (kubectl -n $FLEET_NAMESPACE get clusters,machines)"
    removed+=("Cluster API clusters")
  else
    already+=("Cluster API clusters")
  fi
  while IFS= read -r o; do
    kc mgmt -n "$FLEET_NAMESPACE" delete configmap "klu-vars-$o" "vault-onboarded-$o" --ignore-not-found >/dev/null
    rm -f -- "$(kubeconfig_path "$o")"
  done < <(defined_clusters)
}

full_down() {
  local purge=$1 force=$2
  if [[ -f "$STATE_DIR/host-route" ]]; then
    if bash "$BOOTSTRAP_DIR/host-routes.sh" remove; then
      removed+=("host route $LB_BGP_SUPERNET via $FRR_IP")
    else
      skipped+=("host route left in place; remove with: sudo ip route del $LB_BGP_SUPERNET via $FRR_IP")
    fi
  else
    already+=("host route (none recorded)")
  fi

  remove_cluster_containers

  if mgmt_exists; then
    if [[ -f "$STATE_DIR/mgmt-created" ]] || ((force == 1)); then
      kind delete cluster --name "$MGMT_CLUSTER" >/dev/null 2>&1 || die "kind delete cluster --name $MGMT_CLUSTER failed"
      removed+=("kind cluster $MGMT_CLUSTER")
    else
      skipped+=("kind cluster $MGMT_CLUSTER exists but .state/mgmt-created is missing (use --force-names)")
    fi
  else
    already+=("kind cluster $MGMT_CLUSTER")
  fi

  local name
  for name in "$FRR_NAME" "$ZOT_NAME"; do
    if container_exists "$name"; then
      if container_is_ours "$name"; then
        docker rm -f "$name" >/dev/null
        removed+=("container $name")
      else
        skipped+=("container $name exists without label $KLU_LABEL_KEY=$KLU_LABEL_VALUE")
      fi
    else
      already+=("container $name")
    fi
  done

  if docker volume inspect "$ZOT_VOLUME" >/dev/null 2>&1; then
    if ((purge == 1)); then
      docker volume rm "$ZOT_VOLUME" >/dev/null
      removed+=("docker volume $ZOT_VOLUME")
    else
      skipped+=("docker volume $ZOT_VOLUME kept as the image cache (--purge-cache removes it)")
    fi
  else
    already+=("docker volume $ZOT_VOLUME")
  fi

  if network_exists; then
    if ! network_is_ours; then
      skipped+=("docker network $DOCKER_NETWORK was not created by klu")
    elif [[ "$(docker network inspect -f '{{len .Containers}}' "$DOCKER_NETWORK")" != 0 ]]; then
      skipped+=("docker network $DOCKER_NETWORK still has attached containers")
    else
      docker network rm "$DOCKER_NETWORK" >/dev/null
      removed+=("docker network $DOCKER_NETWORK")
    fi
  else
    already+=("docker network $DOCKER_NETWORK")
  fi

  if [[ -d "$KUBECONFIG_DIR" ]]; then
    find "$KUBECONFIG_DIR" -maxdepth 1 -type f -delete
    removed+=("derived kubeconfigs in $KUBECONFIG_DIR")
  fi
  [[ -n "$STATE_DIR" && "$(basename "$STATE_DIR")" == .state ]] || die "refusing to remove unexpected state path '$STATE_DIR'"
  if [[ -d "$STATE_DIR" ]]; then
    rm -rf -- "$STATE_DIR"
    removed+=("state directory $STATE_DIR")
  fi
}

main() {
  local only=0 purge=0 force=0 item
  while (($# > 0)); do
    case "$1" in
      -h | --help)
        usage
        return 0
        ;;
      --clusters-only) only=1 ;;
      --purge-cache) purge=1 ;;
      --force-names) force=1 ;;
      *) die "unknown argument '$1' (see --help)" ;;
    esac
    shift
  done
  need docker kind kubectl
  docker info >/dev/null 2>&1 || die "docker daemon not reachable; nothing removed"
  mkdir -p "$STATE_DIR"

  if ((only == 1)); then
    clusters_only
  else
    full_down "$purge" "$force"
  fi

  for item in "${removed[@]+"${removed[@]}"}"; do printf 'removed: %s\n' "$item"; done
  for item in "${already[@]+"${already[@]}"}"; do printf 'already gone: %s\n' "$item"; done
  for item in "${skipped[@]+"${skipped[@]}"}"; do printf 'skipped: %s\n' "$item"; done
}

main "$@"
