#!/usr/bin/env bash
# The Flux artifact holds exactly clusters/, infrastructure/ and cluster-classes/ (SPEC 5.3) and nothing secret or executable.
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"
cd "$ROOT"

line="$(grep -E '^ARTIFACT_PATHS=' bootstrap/push.sh)" || line=""
if [[ "$line" == 'ARTIFACT_PATHS=(clusters infrastructure cluster-classes)' ]]; then
  ok "push.sh pushes exactly clusters infrastructure cluster-classes"
else
  bad "bootstrap/push.sh ARTIFACT_PATHS is '$line'"
fi
# shellcheck disable=SC2016 # the literal text $stage is what is searched for
if [[ "$(grep -c -- '--path=' bootstrap/push.sh)" == 1 ]] && grep -qF -- '--path="$stage"' bootstrap/push.sh; then
  ok "push.sh pushes only the staged copy"
else
  bad "bootstrap/push.sh must pass exactly one --path, the staged copy"
fi
for p in clusters infrastructure cluster-classes; do
  [[ -d "$p" ]] || bad "$p/ is missing"
done
found="$(find clusters infrastructure cluster-classes \( -name '*.sh' -o -name '*.key' -o -name '*.pem' -o -name '*.env' -o -name '.secrets' -o -name 'init.json' \) -print)"
if [[ -z "$found" ]]; then ok "no scripts, keys or env files inside the artifact paths"; else bad "files that must not be pushed: $found"; fi
if grep -rIlE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----' clusters infrastructure cluster-classes >/dev/null; then
  bad "a private key is inside the artifact paths"
else
  ok "no private key material inside the artifact paths"
fi
if grep -rIn --include='*.yaml' -E '^kind: Secret$' -A12 clusters infrastructure cluster-classes | grep -E '^\S+-[0-9]+-(data|stringData):' >/dev/null; then
  bad "a Secret with inline data is inside the artifact paths"
else
  ok "no Secret with inline data inside the artifact paths"
fi
finish artifact-paths
