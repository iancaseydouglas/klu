#!/usr/bin/env bash
# Secret-handling rules for scripts (SPEC 5.10) plus the hygiene rules of SPEC section 9.
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"
cd "$ROOT"

mapfile -t scripts < <(find bootstrap tests -name '*.sh' -o -name '*.bash' -o -name '*.bats' | sort)

report() { # description hits
  if [[ -n "$2" ]]; then
    bad "$1"
    printf '%s\n' "$2"
  else
    ok "$1"
  fi
}
hits() { grep -nHE "$@" || true; } # grep exits 1 when nothing matches, which is the passing case

for entry in .secrets/ .state/ .bin/ .cache/; do
  if grep -qxF -- "$entry" .gitignore; then ok ".gitignore lists $entry"; else bad ".gitignore does not list $entry"; fi
done
tracked="$(git ls-files -- .secrets .state 2>/dev/null)" || tracked=""
report "nothing under .secrets/ or .state/ is tracked by git" "$tracked"

report "no 'set -x' in any script" "$(hits '(^|[[:space:];])set +-[a-wyz]*x' "${scripts[@]}")"
report "no echo or printf of a token, password or key variable" \
  "$(hits '(echo|printf)[^|]*\$\{?[A-Za-z_]*(TOKEN|token|PASSWORD|password|UNSEAL|unseal|JWT|jwt)[A-Za-z_]*\}?' "${scripts[@]}")"
report "the root token is read only by the scripts allowed to (SPEC 5.10)" \
  "$(grep -lE 'root_token|vault_ha|vault_transit' bootstrap/*.sh | grep -vE '^bootstrap/(vault-bootstrap|vault-onboard|transit-vault|verify)\.sh$' || true)" # grep -v exits 1 when every file is allowed
report "every '|| true' carries a same-line reason" "$(hits '\|\| true' "${scripts[@]}" Makefile | grep -vE '\|\| true.*#' || true)" # no line left means all are explained
report "every shellcheck disable names a code and a reason" "$(hits '# shellcheck +disable' "${scripts[@]}" | grep -vE '# shellcheck +disable=SC[0-9]+ +# +\S' || true)" # no line left means all are explained
report "no bare 'sleep' used as synchronisation outside wait_until" \
  "$(hits '^[[:space:]]*sleep ' bootstrap/*.sh)"
report "every bootstrap script sets strict mode" "$(grep -L '^set -euo pipefail$' bootstrap/*.sh || true)" # -L lists files lacking the line
report "every bootstrap script has --help" "$(grep -L 'usage()' bootstrap/*.sh || true)" # -L lists files lacking the function

words=('TO''DO' 'FIX''ME' 'X''XX' 'T''BD' 'change''me' 'not imple''mented' 'co-auth''ored' 'generated ''with')
pattern="($(IFS='|'; echo "${words[*]}"))"
report "no leftover markers" "$(grep -rInE --exclude-dir=.git --exclude-dir=.bin --exclude-dir=.cache --exclude-dir=.secrets --exclude-dir=.state \
  --exclude-dir=dashboards --exclude-dir=upstream -i -- "$pattern" . || true)" # grep exits 1 when nothing matches, which is the passing case
finish no-secrets
