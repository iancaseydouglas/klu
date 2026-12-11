#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

BIN_DIR="$KLU_ROOT/.bin"
DL_DIR="$CACHE_DIR/tools"

usage() {
  cat <<'EOF'
usage: bootstrap/tools.sh static|runtime

Installs the tools of that group from config/tools.lock into .bin/ (user space, no sudo).
Every download is verified against the pinned sha256 before it is unpacked.
  static    kustomize helm flux kubeconform shellcheck gitleaks yq bats yamllint
  runtime   kubectl kind clusterctl cilium
EOF
}

install_one() { # name version format url sha
  local name=$1 version=$2 format=$3 url=$4 sha=$5 file have marker
  marker="$BIN_DIR/.installed-$name"
  if [[ -f "$marker" && "$(<"$marker")" == "$version $sha" ]]; then
    unchanged "$name $version"
    return 0
  fi
  file="$DL_DIR/$name-$version"
  if [[ ! -f "$file" ]]; then
    curl -fsSL --retry 2 --connect-timeout 15 --max-time 600 -o "$file.part" "$url" || die "download failed: $url"
    mv -- "$file.part" "$file"
  fi
  have="$(sha256sum "$file" | cut -d' ' -f1)"
  [[ "$have" == "$sha" ]] || die "$file has sha256 $have, config/tools.lock pins $sha; delete the file and retry"
  case "$format" in
    bin) install -m 755 "$file" "$BIN_DIR/$name" ;;
    tgz:*)
      tar -xzf "$file" -C "$DL_DIR" "${format#tgz:}"
      install -m 755 "$DL_DIR/${format#tgz:}" "$BIN_DIR/$name"
      ;;
    txz:*)
      tar -xJf "$file" -C "$DL_DIR" "${format#txz:}"
      install -m 755 "$DL_DIR/${format#txz:}" "$BIN_DIR/$name"
      ;;
    tree)
      rm -rf -- "$BIN_DIR/$name-tree"
      mkdir -p "$BIN_DIR/$name-tree"
      tar -xzf "$file" -C "$BIN_DIR/$name-tree" --strip-components=1
      ln -sfn "$name-tree/bin/$name" "$BIN_DIR/$name"
      ;;
    wheel)
      mkdir -p "$BIN_DIR/pylib"
      python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$file" "$BIN_DIR/pylib"
      ;;
    *) die "config/tools.lock: unknown format '$format' for $name" ;;
  esac
  printf '%s %s\n' "$version" "$sha" >"$marker"
  changed "$name $version installed into .bin/"
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  local group="${1:-}" g name version format url sha
  [[ "$group" == static || "$group" == runtime ]] || die "expected 'static' or 'runtime' (see --help)"
  need curl tar sha256sum python3
  mkdir -p "$BIN_DIR" "$DL_DIR"
  while IFS=' ' read -r g name version format url sha; do
    [[ "$g" == "$group" ]] || continue
    install_one "$name" "$version" "$format" "$url" "$sha"
  done <"$KLU_ROOT/config/tools.lock"
  if [[ "$group" == static ]]; then
    cat >"$BIN_DIR/yamllint" <<'EOF'
#!/usr/bin/env bash
PYTHONPATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/pylib" exec python3 -m yamllint "$@"
EOF
    chmod 755 "$BIN_DIR/yamllint"
  fi
}

main "$@"
