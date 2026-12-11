#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/registry.sh

Ensures the Zot registry container '$ZOT_NAME' at $ZOT_IP:$ZOT_PORT on network '$DOCKER_NETWORK',
published on 127.0.0.1:$ZOT_PORT, with its data in the docker volume '$ZOT_VOLUME'.
It is the pull-through cache for docker.io, ghcr.io, quay.io and registry.k8s.io
and holds the Flux artifact and the Helm charts.
EOF
}

zot_answers() { curl -fsS --max-time 3 "http://127.0.0.1:$ZOT_PORT/v2/" >/dev/null; }

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need docker curl
  network_exists || die "docker network $DOCKER_NETWORK missing: run bootstrap/network.sh"

  if ! docker volume inspect "$ZOT_VOLUME" >/dev/null 2>&1; then
    docker volume create --label "$KLU_LABEL_KEY=$KLU_LABEL_VALUE" "$ZOT_VOLUME" >/dev/null
    changed "docker volume $ZOT_VOLUME created"
  fi

  if container_exists "$ZOT_NAME"; then
    container_is_ours "$ZOT_NAME" || die "container '$ZOT_NAME' exists without label $KLU_LABEL_KEY=$KLU_LABEL_VALUE"
    if [[ "$(container_state "$ZOT_NAME")" == running ]]; then
      unchanged "container $ZOT_NAME"
    else
      docker start "$ZOT_NAME" >/dev/null
      changed "container $ZOT_NAME started"
    fi
  else
    docker create --name "$ZOT_NAME" \
      --label "$KLU_LABEL_KEY=$KLU_LABEL_VALUE" \
      --network "$DOCKER_NETWORK" --ip "$ZOT_IP" \
      --publish "127.0.0.1:$ZOT_PORT:$ZOT_PORT" \
      --volume "$ZOT_VOLUME:/var/lib/registry" \
      "$ZOT_IMAGE" >/dev/null
    docker cp "$KLU_ROOT/config/zot/config.json" "$ZOT_NAME:/etc/zot/config.json"
    docker start "$ZOT_NAME" >/dev/null
    changed "container $ZOT_NAME created ($ZOT_IP:$ZOT_PORT)"
  fi

  wait_until "$ZOT_NAME answering on http://127.0.0.1:$ZOT_PORT/v2/" "$T_SHORT" 2 zot_answers ||
    die "Zot did not answer on http://127.0.0.1:$ZOT_PORT/v2/ within ${T_SHORT}s (docker logs $ZOT_NAME)"
}

main "$@"
