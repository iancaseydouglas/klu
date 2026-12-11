#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<EOF
usage: bootstrap/seed.sh [--phase N]

Generates key material under .secrets/ (once) and seeds the Secrets that must exist before
Flux-managed workloads start:
  phase >= 1  fleet-wide Cilium CA  -> Secret $FLEET_NAMESPACE/klu-cilium-ca on $MGMT_CLUSTER
  phase >= 3  lab CA, Transit listener cert -> Secret vault-transit/vault-transit-tls on $MGMT_CLUSTER
              HA Vault listener cert       -> Secret vault/vault-tls on shared-services
Private keys never leave .secrets/ except as those Secrets. Paths are logged, contents are not.
EOF
}

gen_ca() { # dir common-name
  local dir=$1 cn=$2
  ensure_private_dir "$dir"
  if [[ -s "$dir/ca.crt" && -s "$dir/ca.key" ]]; then
    unchanged "CA $dir/ca.crt"
    return 0
  fi
  (
    umask 077
    openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 3650 -subj "/CN=$cn" \
      -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
      -keyout "$dir/ca.key" -out "$dir/ca.crt" 2>/dev/null
  ) || die "openssl could not create the CA in $dir"
  chmod 600 "$dir/ca.key" "$dir/ca.crt"
  changed "CA $dir/ca.crt created (CN $cn)"
}

leaf_current() { # ca-dir dir name sans
  local ca=$1 dir=$2 name=$3 sans=$4
  [[ -s "$dir/$name.crt" && -s "$dir/$name.key" && -f "$dir/$name.sans" ]] || return 1
  [[ "$(<"$dir/$name.sans")" == "$sans" ]] || return 1
  openssl verify -CAfile "$ca/ca.crt" "$dir/$name.crt" >/dev/null 2>&1 || return 1
  openssl x509 -in "$dir/$name.crt" -noout -checkend 2592000 >/dev/null 2>&1
}

issue_leaf() { # ca-dir dir name common-name sans
  local ca=$1 dir=$2 name=$3 cn=$4 sans=$5 ext csr
  ensure_private_dir "$dir"
  if leaf_current "$ca" "$dir" "$name" "$sans"; then
    unchanged "certificate $dir/$name.crt"
    return 0
  fi
  ext="$(mktmp)"
  csr="$(mktmp)"
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=%s\n' "$sans" >"$ext"
  (
    umask 077
    openssl req -newkey rsa:2048 -nodes -sha256 -subj "/CN=$cn" -keyout "$dir/$name.key" -out "$csr" 2>/dev/null &&
      openssl x509 -req -in "$csr" -CA "$ca/ca.crt" -CAkey "$ca/ca.key" -CAcreateserial \
        -days 825 -sha256 -extfile "$ext" -out "$dir/$name.crt" 2>/dev/null
  ) || die "openssl could not issue $dir/$name.crt"
  printf '%s\n' "$sans" >"$dir/$name.sans"
  chmod 600 "$dir/$name.key" "$dir/$name.crt" "$dir/$name.sans"
  changed "certificate $dir/$name.crt issued (SANs $sans)"
}

ensure_namespace() { # target namespace
  kc "$1" get namespace "$2" >/dev/null 2>&1 && return 0
  kc "$1" create namespace "$2" --dry-run=client -o yaml | kapply "$1" -f -
}

seed_tls_secret() { # target namespace secret ca-dir dir name
  local target=$1 ns=$2 secret=$3 ca=$4 dir=$5 name=$6
  ensure_namespace "$target" "$ns"
  kc "$target" -n "$ns" create secret generic "$secret" \
    --from-file=ca.crt="$ca/ca.crt" --from-file=tls.crt="$dir/$name.crt" --from-file=tls.key="$dir/$name.key" \
    --dry-run=client -o yaml | kapply "$target" -f -
}

seed_cilium_ca() {
  local dir="$SECRETS_DIR/cilium-ca" values
  gen_ca "$dir" "klu cilium ca"
  values="$(mktmp)"
  {
    printf 'tls:\n  ca:\n    cert: %s\n' "$(base64 -w0 "$dir/ca.crt")"
    printf '    key: %s\n' "$(base64 -w0 "$dir/ca.key")"
  } >"$values"
  kc mgmt -n "$FLEET_NAMESPACE" create secret generic klu-cilium-ca --from-file=values.yaml="$values" \
    --dry-run=client -o yaml | kapply mgmt -f -
}

seed_vault_tls() {
  local ca="$SECRETS_DIR/lab-ca" transit="$SECRETS_DIR/transit" vault="$SECRETS_DIR/vault" vip
  gen_ca "$ca" "klu lab ca"
  issue_leaf "$ca" "$transit" tls vault-transit \
    "IP:$(mgmt_node_ip),IP:127.0.0.1,DNS:vault-transit.vault-transit.svc,DNS:vault-transit.vault-transit.svc.cluster.local"
  seed_tls_secret mgmt vault-transit vault-transit-tls "$ca" "$transit" tls

  vip="$(lb_var VAULT_IP)"
  issue_leaf "$ca" "$vault" tls vault \
    "IP:$vip,IP:127.0.0.1,DNS:vault.klu.local,DNS:vault.vault.svc,DNS:vault-active.vault.svc,DNS:*.vault-internal,DNS:*.vault-internal.vault.svc.cluster.local"
  if [[ -f "$(kubeconfig_path shared-services)" ]]; then
    seed_tls_secret shared-services vault vault-tls "$ca" "$vault" tls
  else
    die "no kubeconfig for shared-services yet (.secrets/kubeconfigs/shared-services): run bootstrap/vars-sync.sh once the cluster has a control plane"
  fi
}

main() {
  local phase=""
  while (($# > 0)); do
    case "$1" in
      -h | --help)
        usage
        return 0
        ;;
      --phase)
        [[ $# -ge 2 ]] || die "--phase needs a value (0-5)"
        phase=$2
        shift 2
        ;;
      *) die "unknown argument '$1' (see --help)" ;;
    esac
  done
  need docker kubectl openssl base64
  phase="${phase:-$(current_phase)}"
  valid_phase "$phase" || die "no phase recorded in .state/phase and none given: use --phase 0..5"
  ensure_private_dir "$SECRETS_DIR"

  seed_cilium_ca
  if ((phase >= 3)); then
    seed_vault_tls
  fi
}

main "$@"
