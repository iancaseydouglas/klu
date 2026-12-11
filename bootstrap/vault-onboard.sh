#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

REVIEWER_NS=klu-system
REVIEWER_SECRET=vault-tokenreviewer-token

usage() {
  cat <<EOF
usage: bootstrap/vault-onboard.sh <cluster>

Gives <cluster> its own Kubernetes auth mount in the HA Vault (auth/k8s-<cluster>):
reads the token-reviewer CA and JWT from Secret $REVIEWER_NS/$REVIEWER_SECRET in the cluster and
the API address from Cluster.spec.controlPlaneEndpoint, rewrites the mount config on every
run, ensures the roles cert-manager, eso and verify, and records ConfigMap
$FLEET_NAMESPACE/vault-onboarded-<cluster> on $MGMT_CLUSTER.
EOF
}

reviewer_ready() {
  [[ -n "$(kc "$1" -n "$REVIEWER_NS" get secret "$REVIEWER_SECRET" -o jsonpath='{.data.token}' 2>/dev/null)" ]]
}

main() {
  if help_requested "$@"; then
    usage
    return 0
  fi
  [[ $# -eq 1 ]] || die "expected exactly one cluster name (see --help)"
  local c=$1 mount host port ca
  is_cluster "$c" || die "unknown cluster '$c' (config/klu.env CLUSTERS: $CLUSTERS)"
  need kubectl jq base64
  mount="k8s-$c"
  [[ -f "$(kubeconfig_path "$c")" ]] || die "no kubeconfig for $c: run bootstrap/vars-sync.sh"

  wait_until "Secret $REVIEWER_NS/$REVIEWER_SECRET with a token in $c" "$T_ROLLOUT" 5 reviewer_ready "$c" ||
    die "Secret $REVIEWER_NS/$REVIEWER_SECRET in $c has no token within ${T_ROLLOUT}s (is Kustomization $FLEET_NAMESPACE/$c-vault-reviewer Ready?)"
  host="$(kc mgmt -n "$FLEET_NAMESPACE" get cluster "$c" -o jsonpath='{.spec.controlPlaneEndpoint.host}')"
  port="$(kc mgmt -n "$FLEET_NAMESPACE" get cluster "$c" -o jsonpath='{.spec.controlPlaneEndpoint.port}')"
  [[ -n "$host" && -n "$port" ]] || die "Cluster $c has no controlPlaneEndpoint"
  ca="$(kc "$c" -n "$REVIEWER_NS" get secret "$REVIEWER_SECRET" -o jsonpath='{.data.ca\.crt}' | base64 -d)"

  if vault_ha auth list -format=json | jq -e --arg p "$mount/" 'has($p)' >/dev/null; then
    unchanged "auth mount $mount/"
  else
    vault_ha auth enable -path="$mount" kubernetes >/dev/null
    changed "auth mount $mount/ enabled"
  fi

  kc "$c" -n "$REVIEWER_NS" get secret "$REVIEWER_SECRET" -o jsonpath='{.data.token}' | base64 -d |
    vault_ha_stdin write "auth/$mount/config" kubernetes_host="https://$host:$port" kubernetes_ca_cert="$ca" \
      token_reviewer_jwt=- >/dev/null || die "writing auth/$mount/config failed"
  log "auth/$mount/config written (kubernetes_host https://$host:$port)"

  vault_ha write "auth/$mount/role/cert-manager" bound_service_account_names=cert-manager \
    bound_service_account_namespaces=cert-manager audience=vault token_policies=pki-issue token_ttl=15m >/dev/null
  vault_ha write "auth/$mount/role/eso" bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets audience=vault token_policies=eso-read token_ttl=15m >/dev/null
  vault_ha write "auth/$mount/role/verify" bound_service_account_names=klu-verify \
    bound_service_account_namespaces="$REVIEWER_NS" audience=vault token_policies=login-only token_ttl=5m >/dev/null
  log "roles cert-manager, eso, verify written on auth/$mount"

  kc mgmt -n "$FLEET_NAMESPACE" create configmap "vault-onboarded-$c" \
    --from-literal=mount="auth/$mount" --from-literal=kubernetesHost="https://$host:$port" \
    --dry-run=client -o yaml | kapply mgmt -f -
}

main "$@"
