#!/usr/bin/env bash
# make static: every static gate of SPEC section 10. Fails on the first gate that fails.
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"
cd "$ROOT"

need_tools yamllint shellcheck kustomize helm kubeconform flux gitleaks yq jq bats python3 openssl curl
python3 -c 'import yaml' 2>/dev/null || {
  echo "FAIL: python3 module PyYAML missing (apt install python3-yaml)"
  exit 1
}

gate() { printf '\n== %s ==\n' "$*"; }
mapfile -t scripts < <(find bootstrap tests -name '*.sh' | sort)

gate "1 yamllint"
yamllint -c .yamllint.yaml .
ok "yamllint clean"

gate "2 shellcheck"
for f in "${scripts[@]}"; do bash -n "$f"; done
shellcheck -x -S style "${scripts[@]}"
ok "${#scripts[@]} scripts parse and are shellcheck-clean at style level"

gate "3 kustomize build"
count=0
while IFS= read -r dir; do
  kustomize build "$dir" >/dev/null || {
    echo "FAIL: kustomize build $dir"
    exit 1
  }
  count=$((count + 1))
done < <(find clusters infrastructure cluster-classes -name kustomization.yaml -exec dirname {} \; | sort)
ok "$count kustomizations build"

gate "4-6 render, helm template, kubeconform -strict with CRD schemas"
bash tests/static/schemas.sh
bash tests/static/render.sh

gate "6 flux build (offline, no substitution)"
flux build kustomization klu-root --namespace fleet --dry-run --path clusters/local/mgmt/root \
  --kustomization-file clusters/local/mgmt/flux/klu-root.yaml >/dev/null
ok "flux build kustomization klu-root --dry-run"

gate "6 dependency graph"
python3 -I tests/static/dag-acyclic.py

gate "7 address plan, versions, artifact paths, secret handling"
python3 -I tests/static/address-plan.py
python3 -I tests/static/versions-agree.py
bash tests/static/artifact-paths.sh
bash tests/static/no-secrets.sh

gate "8 bats"
bats tests/bats

gate "9 gitleaks"
gitleaks dir --config .gitleaks.toml --no-banner --redact .
if git rev-parse --git-dir >/dev/null 2>&1; then
  gitleaks git --config .gitleaks.toml --no-banner --redact .
fi
ok "gitleaks found nothing in the tree or the history"

printf '\nSTATIC: ALL GATES PASSED\n'
