#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

ARTIFACT_PATHS=(clusters infrastructure cluster-classes)
REGISTRY="127.0.0.1:$ZOT_PORT"
FLEET_REPO="klu/fleet"
CHART_REPO="klu/charts"

usage() {
  cat <<EOF
usage: bootstrap/push.sh

Pushes to the local registry ($REGISTRY):
  - the Helm charts pinned in config/charts.lock (sha256-verified) to oci://$REGISTRY/$CHART_REPO
  - the Flux artifact (${ARTIFACT_PATHS[*]} only) to oci://$REGISTRY/$FLEET_REPO:<tag>, re-tagged :dev
The tag is the git short sha for a clean tree, otherwise dirty-<content hash>.
EOF
}

tag_exists() { # repo tag
  curl -fsS --max-time 10 "http://$REGISTRY/v2/$1/tags/list" 2>/dev/null | jq -e --arg t "$2" '.tags // [] | index($t) != null' >/dev/null
}

tag_digest() { # repo tag
  curl -fsSI --max-time 10 -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    "http://$REGISTRY/v2/$1/manifests/$2" 2>/dev/null | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" {print $2}'
}

push_charts() {
  local name version repo sha file have
  mkdir -p "$CACHE_DIR/charts"
  while IFS=' ' read -r name version repo sha; do
    [[ -n "$name" && "$name" != \#* ]] || continue
    file="$CACHE_DIR/charts/$name-$version.tgz"
    if [[ ! -f "$file" ]]; then
      helm pull "$name" --repo "$repo" --version "$version" --destination "$CACHE_DIR/charts" >/dev/null ||
        die "helm pull $name $version from $repo failed"
    fi
    have="$(sha256sum "$file" | cut -d' ' -f1)"
    [[ "$have" == "$sha" ]] || die "chart $file has sha256 $have, config/charts.lock pins $sha"
    if tag_exists "$CHART_REPO/$name" "$version"; then
      unchanged "chart $name $version in registry"
    else
      helm push "$file" "oci://$REGISTRY/$CHART_REPO" --plain-http >/dev/null || die "helm push $name $version failed"
      changed "chart $name $version pushed"
    fi
  done <"$KLU_ROOT/config/charts.lock"
}

content_hash() {
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)
}

push_fleet() {
  local stage p sha branch tag source
  stage="$(mktmpdir)"
  for p in "${ARTIFACT_PATHS[@]}"; do
    cp -R "$KLU_ROOT/$p" "$stage/$p"
  done
  sha="$(git -C "$KLU_ROOT" rev-parse HEAD 2>/dev/null)" || sha="0000000000000000000000000000000000000000"
  branch="$(git -C "$KLU_ROOT" branch --show-current 2>/dev/null)" || branch=""
  source="$(git -C "$KLU_ROOT" config --get remote.origin.url 2>/dev/null)" || source="local"
  if [[ -z "$(git -C "$KLU_ROOT" status --porcelain -- "${ARTIFACT_PATHS[@]}" 2>/dev/null)" && "$sha" != 0000* ]]; then
    tag="${sha:0:12}"
  else
    tag="dirty-$(content_hash "$stage")"
  fi

  if tag_exists "$FLEET_REPO" "$tag"; then
    unchanged "artifact $FLEET_REPO:$tag in registry"
  else
    flux push artifact "oci://$REGISTRY/$FLEET_REPO:$tag" --path="$stage" \
      --source="$source" --revision="${branch:-detached}@sha1:$sha" --insecure-registry >/dev/null ||
      die "flux push artifact $FLEET_REPO:$tag failed"
    changed "artifact $FLEET_REPO:$tag pushed"
  fi
  if [[ -n "$(tag_digest "$FLEET_REPO" "$tag")" && "$(tag_digest "$FLEET_REPO" dev)" == "$(tag_digest "$FLEET_REPO" "$tag")" ]]; then
    unchanged "tag $FLEET_REPO:dev"
  else
    flux tag artifact "oci://$REGISTRY/$FLEET_REPO:$tag" --tag dev --insecure-registry >/dev/null ||
      die "flux tag artifact $FLEET_REPO:$tag as dev failed"
    changed "tag $FLEET_REPO:dev -> $tag"
  fi
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need curl jq helm flux git sha256sum
  curl -fsS --max-time 5 "http://$REGISTRY/v2/" >/dev/null || die "registry not answering on http://$REGISTRY/v2/: run bootstrap/registry.sh"
  push_charts
  push_fleet
}

main "$@"
