#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

NS=vault-transit
POD=vault-transit-0
KEY=klu-autounseal
DIR="$SECRETS_DIR/transit"

usage() {
  cat <<EOF
usage: bootstrap/transit-vault.sh

Initialises (once) and unseals the Transit Vault in $MGMT_CLUSTER/$NS, ensures the transit
engine, the key '$KEY', the policy of the same name and an orphan periodic token for the HA
Vault, and stores that token as Secret vault/vault-transit-token on shared-services.
Unseal key and root token live only in .secrets/transit/init.json (0600).
Run it again after any restart of the Transit pod (make unseal-transit).
EOF
}

status_field() {
  local out
  out="$(kc mgmt -n "$NS" exec "$POD" -c vault -- vault status -format=json 2>/dev/null)" || true # vault status exits 2 while sealed and still prints JSON
  [[ -n "$out" ]] || return 1
  jq -er ".$1 | tostring" <<<"$out"
}

init_once() {
  local tmp
  if [[ "$(status_field initialized)" == true ]]; then
    [[ -s "$DIR/init.json" ]] ||
      die "Transit Vault is initialised but $DIR/init.json is missing; its unseal key is gone, rebuild with make down"
    unchanged "Transit Vault initialised"
    return 0
  fi
  tmp="$(mktmp)"
  kc mgmt -n "$NS" exec "$POD" -c vault -- vault operator init -key-shares=1 -key-threshold=1 -format=json >"$tmp" ||
    die "vault operator init failed in $NS/$POD"
  install -m 600 "$tmp" "$DIR/init.json"
  changed "Transit Vault initialised, keys in $DIR/init.json"
}

unseal() {
  if [[ "$(status_field sealed)" == false ]]; then
    unchanged "Transit Vault unsealed"
    return 0
  fi
  jq -er '.unseal_keys_b64[0]' "$DIR/init.json" |
    kc mgmt -n "$NS" exec -i "$POD" -c vault -- sh -c 'IFS= read -r K; exec vault operator unseal "$K" >/dev/null' ||
    die "vault operator unseal failed in $NS/$POD"
  [[ "$(status_field sealed)" == false ]] || die "Transit Vault still sealed after unseal"
  changed "Transit Vault unsealed"
}

configure() {
  local policy
  if vault_transit secrets list -format=json | jq -e 'has("transit/")' >/dev/null; then
    unchanged "secrets engine transit/"
  else
    vault_transit secrets enable transit >/dev/null
    changed "secrets engine transit/ enabled"
  fi
  if vault_transit read "transit/keys/$KEY" >/dev/null 2>&1; then
    unchanged "transit key $KEY"
  else
    vault_transit write -f "transit/keys/$KEY" >/dev/null
    changed "transit key $KEY created"
  fi
  policy="$(printf 'path "transit/encrypt/%s" {\n  capabilities = ["update"]\n}\npath "transit/decrypt/%s" {\n  capabilities = ["update"]\n}' "$KEY" "$KEY")"
  if [[ "$(vault_transit policy read "$KEY" 2>/dev/null)" == "$policy" ]]; then
    unchanged "policy $KEY"
  else
    vault_transit_stdin policy write "$KEY" - <<<"$policy" >/dev/null
    changed "policy $KEY written"
  fi
}

token_valid() {
  local accessor
  [[ -s "$DIR/autounseal-token.json" ]] || return 1
  accessor="$(jq -er .auth.accessor "$DIR/autounseal-token.json")" || return 1
  vault_transit token lookup -accessor "$accessor" >/dev/null 2>&1
}

ensure_token() {
  local tmp
  if token_valid; then
    unchanged "auto-unseal token ($DIR/autounseal-token.json)"
    return 0
  fi
  tmp="$(mktmp)"
  vault_transit token create -orphan -period=24h -policy="$KEY" -format=json >"$tmp" ||
    die "vault token create for policy $KEY failed"
  install -m 600 "$tmp" "$DIR/autounseal-token.json"
  changed "auto-unseal token created ($DIR/autounseal-token.json)"
}

publish_token() {
  local tmp
  if [[ ! -f "$(kubeconfig_path shared-services)" ]]; then
    log "no kubeconfig for shared-services; Secret vault/vault-transit-token not written"
    return 0
  fi
  tmp="$(mktmp)"
  jq -ej .auth.client_token "$DIR/autounseal-token.json" >"$tmp"
  kc shared-services get namespace vault >/dev/null 2>&1 ||
    kc shared-services create namespace vault --dry-run=client -o yaml | kapply shared-services -f -
  kc shared-services -n vault create secret generic vault-transit-token --from-file=token="$tmp" \
    --dry-run=client -o yaml | kapply shared-services -f -
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need kubectl jq
  ensure_private_dir "$SECRETS_DIR" "$DIR"
  wait_until "pod $NS/$POD answering 'vault status'" "$T_ROLLOUT" 5 status_field initialized ||
    die "pod $NS/$POD did not answer 'vault status' within ${T_ROLLOUT}s (is HelmRelease $FLEET_NAMESPACE/vault-transit Ready?)"
  init_once
  unseal
  configure
  ensure_token
  publish_token
}

main "$@"
