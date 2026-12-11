#!/usr/bin/env bash
# Sourced by the static test scripts after `set -euo pipefail`.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
CACHE="$ROOT/tests/.cache"
PATH="$ROOT/.bin:$PATH"
export PATH
# shellcheck source=../../config/versions.env
source "$ROOT/config/versions.env"
K8S_SCHEMA_VERSION="${KUBERNETES_VERSION#v}"

FAILS=0
ok() { printf 'ok: %s\n' "$*"; }
bad() {
  printf 'FAIL: %s\n' "$*"
  FAILS=$((FAILS + 1))
}
finish() {
  if ((FAILS > 0)); then
    printf '%s: %d failure(s)\n' "$1" "$FAILS"
    exit 1
  fi
  printf '%s: passed\n' "$1"
}

need_tools() {
  local t missing=()
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  if ((${#missing[@]} > 0)); then
    printf 'FAIL: missing tools: %s (make tools-static installs the pinned versions into .bin/)\n' "${missing[*]}"
    exit 1
  fi
}

# fetch_pinned <url> <sha256> <dest>: download once, verify always
fetch_pinned() {
  local url=$1 sha=$2 dest=$3 have
  if [[ ! -f "$dest" ]]; then
    mkdir -p "$(dirname "$dest")"
    curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 -o "$dest.part" "$url" || {
      printf 'FAIL: download failed: %s\n' "$url"
      exit 1
    }
    mv -- "$dest.part" "$dest"
  fi
  have="$(sha256sum "$dest" | cut -d' ' -f1)"
  if [[ "$have" != "$sha" ]]; then
    printf 'FAIL: %s has sha256 %s, pinned %s\n' "$dest" "$have" "$sha"
    exit 1
  fi
}

# fetch_charts: every chart of config/charts.lock into tests/.cache/charts, sha256-verified
fetch_charts() {
  local name version repo sha file
  mkdir -p "$CACHE/charts"
  while IFS=' ' read -r name version repo sha; do
    [[ -n "$name" && "$name" != \#* ]] || continue
    file="$CACHE/charts/$name-$version.tgz"
    if [[ ! -f "$file" ]]; then
      helm pull "$name" --repo "$repo" --version "$version" --destination "$CACHE/charts" >/dev/null || {
        printf 'FAIL: helm pull %s %s from %s\n' "$name" "$version" "$repo"
        exit 1
      }
    fi
    if [[ "$(sha256sum "$file" | cut -d' ' -f1)" != "$sha" ]]; then
      printf 'FAIL: %s does not match the sha256 in config/charts.lock\n' "$file"
      exit 1
    fi
  done <"$ROOT/config/charts.lock"
}

kubeconform_fleet() {
  kubeconform -strict -summary -kubernetes-version "$K8S_SCHEMA_VERSION" \
    -schema-location default \
    -schema-location "$CACHE/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$@"
}
