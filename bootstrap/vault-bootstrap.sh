#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

DIR="$SECRETS_DIR/vault"
PKI_DIR="$SECRETS_DIR/pki"

usage() {
  cat <<EOF
usage: bootstrap/vault-bootstrap.sh

Bootstraps the HA Vault on shared-services. Every step reads before it writes:
  1. wait for vault-0, initialise once (1 recovery share) into .secrets/vault/init.json
  2. wait for the active node and three Raft voters
  3. audit device, KV v2 at secret/, PKI root (pki) and intermediate (pki_int),
     roles klu-workloads and klu-hubble, policies pki-issue and eso-read, demo secrets
  4. export the CA files to .secrets/pki/
It never re-initialises: an initialised Vault without init.json is an error.
EOF
}

status_field() { # pod field
  local out
  out="$(kc shared-services -n vault exec "$1" -c vault -- vault status -format=json 2>/dev/null)" || true # vault status exits 2 while sealed and still prints JSON
  [[ -n "$out" ]] || return 1
  jq -er ".$2 | tostring" <<<"$out"
}
unsealed() { [[ "$(status_field "$1" sealed)" == false ]]; }
voters() { vault_ha operator raft list-peers -format=json | jq -e '[.data.config.servers[] | select(.voter)] | length == 3' >/dev/null; }

init_once() {
  local tmp
  if [[ "$(status_field vault-0 initialized)" == true ]]; then
    [[ -s "$DIR/init.json" ]] ||
      die "Vault is initialised but $DIR/init.json is missing; the root token is gone, rebuild the clusters (make down-clusters && make up)"
    unchanged "Vault initialised"
    return 0
  fi
  tmp="$(mktmp)"
  kc shared-services -n vault exec vault-0 -c vault -- \
    vault operator init -recovery-shares=1 -recovery-threshold=1 -format=json >"$tmp" ||
    die "vault operator init failed on vault-0 (is the Transit Vault unsealed and Secret vault/vault-transit-token present?)"
  install -m 600 "$tmp" "$DIR/init.json"
  changed "Vault initialised, recovery key and root token in $DIR/init.json"
}

has_mount() { vault_ha "$1" list -format=json | jq -e --arg p "$2" 'has($p)' >/dev/null; }

ensure_mounts() {
  if has_mount audit stdout/; then
    unchanged "audit device stdout/"
  else
    vault_ha audit enable -path=stdout file file_path=stdout >/dev/null
    changed "audit device stdout/ enabled"
  fi
  if has_mount secrets secret/; then
    unchanged "secrets engine secret/"
  else
    vault_ha secrets enable -path=secret -version=2 kv >/dev/null
    changed "secrets engine secret/ (kv v2) enabled"
  fi
  local m
  for m in pki pki_int; do
    if has_mount secrets "$m/"; then
      unchanged "secrets engine $m/"
    else
      vault_ha secrets enable -path="$m" pki >/dev/null
      changed "secrets engine $m/ enabled"
    fi
  done
  vault_ha secrets tune -max-lease-ttl=87600h pki >/dev/null
  vault_ha secrets tune -max-lease-ttl=43800h pki_int >/dev/null
}

has_issuer() { vault_ha list -format=json "$1/issuers" 2>/dev/null | jq -e 'length > 0' >/dev/null; }

ensure_pki() {
  local vip csr signed
  vip="$(lb_var VAULT_IP)"
  if has_issuer pki; then
    unchanged "pki root CA"
  else
    vault_ha write -format=json pki/root/generate/internal common_name='klu root' issuer_name=klu-root ttl=87600h >/dev/null
    changed "pki root CA 'klu root' generated"
  fi
  if has_issuer pki_int; then
    unchanged "pki_int intermediate CA"
  else
    csr="$(vault_ha write -format=json pki_int/intermediate/generate/internal common_name='klu intermediate' | jq -er .data.csr)"
    signed="$(vault_ha write -format=json pki/root/sign-intermediate csr="$csr" format=pem_bundle ttl=43800h |
      jq -er '[.data.certificate] + (.data.ca_chain // []) | unique | join("\n")')"
    vault_ha write pki_int/intermediate/set-signed certificate="$signed" >/dev/null
    changed "pki_int intermediate CA signed by the root"
  fi
  local m
  for m in pki pki_int; do
    vault_ha write "$m/config/urls" \
      issuing_certificates="https://$vip:8200/v1/$m/ca" \
      crl_distribution_points="https://$vip:8200/v1/$m/crl" >/dev/null
  done
  vault_ha write pki_int/roles/klu-workloads \
    allowed_domains=klu.local,svc.cluster.local,svc allow_subdomains=true allow_bare_domains=true \
    allow_ip_sans=true require_cn=false max_ttl=72h >/dev/null
  vault_ha write pki_int/roles/klu-hubble \
    allowed_domains=cilium.io allow_subdomains=true allow_wildcard_certificates=true \
    allow_ip_sans=true require_cn=false max_ttl=72h >/dev/null
  log "pki URLs and roles klu-workloads, klu-hubble written"
}

write_policy() { # name body
  if [[ "$(vault_ha policy read "$1" 2>/dev/null)" == "$2" ]]; then
    unchanged "policy $1"
  else
    vault_ha_stdin policy write "$1" - <<<"$2" >/dev/null
    changed "policy $1 written"
  fi
}

ensure_policies() {
  write_policy pki-issue 'path "pki_int/sign/klu-workloads" {
  capabilities = ["create", "update"]
}
path "pki_int/issue/klu-workloads" {
  capabilities = ["create", "update"]
}
path "pki_int/sign/klu-hubble" {
  capabilities = ["create", "update"]
}'
  write_policy eso-read 'path "secret/data/klu/*" {
  capabilities = ["read"]
}
path "secret/metadata/klu/*" {
  capabilities = ["read", "list"]
}'
  write_policy login-only 'path "auth/token/lookup-self" {
  capabilities = ["read"]
}'
}

ensure_secrets() {
  if vault_ha kv get secret/klu/demo >/dev/null 2>&1; then
    unchanged "secret/klu/demo"
  else
    vault_ha kv put secret/klu/demo message='hello from klu vault' >/dev/null
    changed "secret/klu/demo written"
  fi
  if vault_ha kv get secret/klu/vm >/dev/null 2>&1; then
    unchanged "secret/klu/vm"
  else
    openssl rand -hex 24 | vault_ha_stdin kv put secret/klu/vm username=klu password=- >/dev/null
    changed "secret/klu/vm written (generated password)"
  fi
}

export_file() { # path field file
  local tmp
  tmp="$(mktmp)"
  vault_ha read -field="$2" "$1" >"$tmp" || die "could not read $1 from Vault"
  if [[ -f "$3" ]] && cmp -s "$tmp" "$3"; then
    unchanged "$3"
  else
    install -m 600 "$tmp" "$3"
    changed "$3 exported"
  fi
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  need kubectl jq openssl cmp
  ensure_private_dir "$SECRETS_DIR" "$DIR" "$PKI_DIR"
  [[ -f "$(kubeconfig_path shared-services)" ]] || die "no kubeconfig for shared-services: run bootstrap/vars-sync.sh"

  wait_until "pod vault/vault-0 answering 'vault status'" "$T_ROLLOUT" 5 status_field vault-0 initialized ||
    die "pod vault/vault-0 did not answer 'vault status' within ${T_ROLLOUT}s (is HelmRelease $FLEET_NAMESPACE/shared-services-vault applied and Secret vault/vault-tls seeded?)"
  init_once
  wait_until "vault-0 unsealed through the Transit seal" "$T_SHORT" 3 unsealed vault-0 ||
    die "vault-0 did not unseal within ${T_SHORT}s (kubectl -n vault logs vault-0; is the Transit Vault unsealed?)"
  wait_until "three Raft voters" "$T_ROLLOUT" 5 voters ||
    die "Vault did not reach three Raft voters within ${T_ROLLOUT}s (vault operator raft list-peers)"

  ensure_mounts
  ensure_pki
  ensure_policies
  ensure_secrets
  export_file pki/cert/ca certificate "$PKI_DIR/klu-root-ca.crt"
  export_file pki_int/cert/ca_chain certificate "$PKI_DIR/klu-chain.crt"
}

main "$@"
