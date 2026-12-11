#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/common.sh"

usage() {
  cat <<'EOF'
usage: bootstrap/verify.sh [phase0|phase1|phase2|phase3|phase4|phase5|all|doctor] [--json] [--negative]

Runs the live acceptance checks of a phase and of every phase below it ('all' = the recorded
phase). One line per check: "ok: <what> [<command>]" or "FAIL: <what> [<command>]".
Exits non-zero if any check failed.

  --json       print the results as a JSON array instead of lines
  --negative   also run the checks that change state and restore it: a mis-bound Vault role
               must turn the ClusterSecretStore not-Ready, and a rotated Vault value must
               reach the cluster within the refresh interval
  doctor       print the state of containers, clusters and Flux objects; never fails

phase0 checks the control cluster alone. Cluster checks cover the enabled clusters only.
LoadBalancer checks from the host need the host route in bgp mode (make host-routes).
EOF
}

RESULTS="$(mktmp)"
FAILS=0
JSON=0
NEGATIVE=0

# check <description> <displayed command> <cmd...>
check() {
  local desc=$1 shown=$2 status=ok
  shift 2
  "$@" >/dev/null 2>&1 || status=FAIL
  [[ "$status" == ok ]] || FAILS=$((FAILS + 1))
  printf '%s\t%s\t%s\n' "$status" "$desc" "$shown" >>"$RESULTS"
  ((JSON == 1)) || printf '%s: %s [%s]\n' "$status" "$desc" "$shown"
}

fleet_json() { kc mgmt -n "$FLEET_NAMESPACE" get "$1" -o json; }
first_node() { node_names "$1" | head -n1; }
node_count() { echo $((1 + $(cluster_var "$1" WORKERS))); }
total_nodes() {
  local c n=0
  while IFS= read -r c; do n=$((n + $(node_count "$c"))); done < <(cluster_list "$1")
  echo "$n"
}
client_curl() { kc "$1" -n klu-demo exec deploy/client -- curl -fsS --max-time 5 "$2"; }

# ---- phase 1 -----------------------------------------------------------------------
capi_available() {
  kc mgmt get deploy -A -o json | jq -e '
    [.items[] | select(.metadata.namespace | test("^(capi|capd)-")) | (.status.availableReplicas // 0) >= 1] | length >= 4 and all'
}
flux_all_ready() {
  fleet_json kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io | jq -e '
    (.items | length) > 0 and ([.items[] | [.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length == 1] | all)'
}
machines_running() {
  kc mgmt -n "$FLEET_NAMESPACE" get machines.cluster.x-k8s.io -l "cluster.x-k8s.io/cluster-name=$1" -o json |
    jq -e --argjson n "$(node_count "$1")" '(.items | length) == $n and ([.items[].status.phase == "Running"] | all)'
}
nodes_ready() {
  kc "$1" get nodes -o json | jq -e --argjson n "$(node_count "$1")" '
    (.items | length) == $n and ([.items[] | [.status.conditions[] | select(.type == "Ready" and .status == "True")] | length == 1] | all)'
}
no_kube_proxy() {
  local rules
  [[ -z "$(kc "$1" -n kube-system get daemonset kube-proxy -o name --ignore-not-found)" ]] || return 1
  rules="$(docker exec "$(first_node "$1")" iptables-save)" || return 1
  ! grep -q KUBE-SERVICES <<<"$rules"
}
cilium_ok() { KUBECONFIG="$(kubeconfig_path "$1")" cilium status --wait --wait-duration 2m; }
pod_egress() {
  kc "$1" delete pod klu-verify-net --ignore-not-found --wait=true >/dev/null 2>&1
  kc "$1" run klu-verify-net --rm -i --restart=Never --quiet --image="$CURL_IMAGE" --pod-running-timeout=3m -- \
    curl -fsS --max-time 20 -o /dev/null https://registry.k8s.io/v2/
}
zot_mirrors() {
  curl -fsS --max-time 10 "http://127.0.0.1:$ZOT_PORT/v2/_catalog" |
    jq -e '[.repositories[] | select(test("^(docker\\.io|ghcr\\.io|quay\\.io|registry\\.k8s\\.io)/"))] | length > 0'
}
zot_artifacts() {
  curl -fsS --max-time 10 "http://127.0.0.1:$ZOT_PORT/v2/klu/fleet/tags/list" | jq -e '.tags | index("dev") != null'
}
routing_mode_is() {
  [[ "$(kc "$1" -n kube-system get configmap cilium-config -o jsonpath='{.data.routing-mode}')" == "$2" ]]
}
node_routes() { # cluster prefix
  local n
  while IFS= read -r n; do
    grep -qF "via $FRR_IP" <<<"$(docker exec "$n" ip route show "$2")" || return 1
  done < <(node_names "$1")
}
frr_has_pod_routes() {
  docker exec "$FRR_NAME" vtysh -c "show ip route $(cluster_var "$1" POD_CIDR) longer-prefixes json" |
    jq -e --argjson n "$(node_count "$1")" '[.[][] | select(.protocol == "bgp")] | length >= $n'
}
cross_node_pods() {
  kc "$1" -n kube-system exec ds/cilium -c cilium-agent -- cilium-health status --probe -o json |
    jq -e --argjson n "$(node_count "$1")" '(.nodes | length) >= $n and
      ([.nodes[]."health-endpoint" | .. | objects | select(has("status")) | .status // "" | select(. != "")] | length == 0)'
}
cp_host_published() {
  [[ -n "$(kc mgmt -n "$FLEET_NAMESPACE" get configmap "klu-vars-$1" -o jsonpath='{.data.CP_HOST}')" ]]
}

phase1() {
  local phase=$1 c
  check "Cluster API controllers Available" "kubectl get deploy -A (capi-*, capd-*)" capi_available
  check "every Flux Kustomization and HelmRelease in $FLEET_NAMESPACE Ready" "kubectl -n $FLEET_NAMESPACE get kustomizations,helmreleases" flux_all_ready
  check "registry holds mirrored repositories" "curl http://127.0.0.1:$ZOT_PORT/v2/_catalog" zot_mirrors
  check "registry holds the fleet artifact tag dev" "curl http://127.0.0.1:$ZOT_PORT/v2/klu/fleet/tags/list" zot_artifacts
  while IFS= read -r c; do
    check "[$c] machines Running" "kubectl -n $FLEET_NAMESPACE get machines -l cluster.x-k8s.io/cluster-name=$c" machines_running "$c"
    check "[$c] control-plane endpoint published in klu-vars-$c" "kubectl -n $FLEET_NAMESPACE get configmap klu-vars-$c" cp_host_published "$c"
    check "[$c] $(node_count "$c") nodes Ready" "kubectl get nodes" nodes_ready "$c"
    check "[$c] no kube-proxy DaemonSet and no KUBE-SERVICES chain" "kubectl -n kube-system get ds kube-proxy; docker exec <node> iptables-save" no_kube_proxy "$c"
    check "[$c] cilium status" "cilium status --wait" cilium_ok "$c"
    if [[ "$ROUTING_MODE" == native ]]; then
      check "[$c] Cilium routes natively" "kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.routing-mode}'" routing_mode_is "$c" native
      check "[$c] every node routes $POD_SUPERNET via $FRR_IP" "docker exec <node> ip route show $POD_SUPERNET" node_routes "$c" "$POD_SUPERNET"
      check "[$c] FRR holds a BGP route to every node's pod CIDR" "docker exec $FRR_NAME vtysh -c 'show ip route $(cluster_var "$c" POD_CIDR) longer-prefixes json'" frr_has_pod_routes "$c"
      check "[$c] pods reach pods on every other node" "kubectl -n kube-system exec ds/cilium -- cilium-health status --probe -o json" cross_node_pods "$c"
    else
      check "[$c] Cilium tunnels over VXLAN" "kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.routing-mode}'" routing_mode_is "$c" tunnel
    fi
    check "[$c] pod resolves DNS and reaches the internet" "kubectl run klu-verify-net --image=$CURL_IMAGE -- curl https://registry.k8s.io/v2/" pod_egress "$c"
  done < <(cluster_list "$phase")
}

# ---- phase 2 -----------------------------------------------------------------------
frr_established() {
  docker exec "$FRR_NAME" vtysh -c 'show bgp summary json' |
    jq -e --argjson n "$1" '[.ipv4Unicast.peers[] | select(.state == "Established")] | length == $n'
}
cilium_bgp_established() {
  local out
  out="$(KUBECONFIG="$(kubeconfig_path "$1")" cilium bgp peers)" || return 1
  [[ "$(grep -ci established <<<"$out")" == "$(node_count "$1")" ]]
}
frr_has_route() {
  docker exec "$FRR_NAME" vtysh -c "show ip route $1/32 json" | jq -e 'length > 0'
}
# answers_as <cluster> <cmd...>: the command's output names that cluster
answers_as() {
  local want=$1 out
  shift
  out="$("$@")" || return 1
  grep -qF "cluster=$want" <<<"$out"
}
lb_from_node() { answers_as "$2" docker exec "$(first_node "$1")" curl -fsS --max-time 5 "http://$3/"; }
lb_from_pod() { answers_as "$2" client_curl "$1" "http://$3/"; }
lb_from_host() { answers_as "$1" curl -fsS --max-time 5 "http://$2/"; }
mesh_ok() { KUBECONFIG="$(kubeconfig_path "$1")" cilium clustermesh status --wait --wait-duration 2m; }
echo_pod_ip() { kc "$1" -n klu-demo get pod -l "app=$2" -o jsonpath='{.items[0].status.podIP}'; }
pod_to_pod() { answers_as "$2" client_curl "$1" "http://$(echo_pod_ip "$2" echo):8080/"; }
global_service() {
  local seen=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    seen+="$(client_curl "$1" http://echo-global.klu-demo.svc.cluster.local/ | sed -n 's/.*cluster=\([^ ]*\).*/\1/p')"$'\n'
  done
  [[ "$(sort -u <<<"$seen" | grep -c .)" -ge 2 ]]
}
policy_allows() { grep -qF restricted <<<"$(client_curl workload-01 "http://$(echo_pod_ip workload-02 restricted):8080/")"; }
policy_denies() { ! client_curl shared-services "http://$(echo_pod_ip workload-02 restricted):8080/"; }

phase2() {
  local a b ip count
  count="$(cluster_list | grep -c .)" || true # grep exits 1 for an empty list
  check "FRR has $(total_nodes 2) Established neighbours" "docker exec $FRR_NAME vtysh -c 'show bgp summary json'" frr_established "$(total_nodes 2)"
  while IFS= read -r a; do
    check "[$a] cilium bgp peers established on every node" "cilium bgp peers" cilium_bgp_established "$a"
    for ip in "$(cluster_lb_var "$a" MESH_IP)" "$(cluster_lb_var "$a" ECHO_IP)"; do
      check "[$a] FRR has a route to $ip" "docker exec $FRR_NAME vtysh -c 'show ip route $ip/32 json'" frr_has_route "$ip"
    done
    if [[ "$LB_MODE" == bgp ]]; then
      check "[$a] every node routes $LB_BGP_SUPERNET via $FRR_IP" "docker exec <node> ip route show $LB_BGP_SUPERNET" node_routes "$a" "$LB_BGP_SUPERNET"
    fi
    check "[$a] clustermesh status" "cilium clustermesh status --wait" mesh_ok "$a"
    ((count < 2)) ||
      check "[$a] global service answers from at least two clusters" "kubectl -n klu-demo exec deploy/client -- curl http://echo-global.klu-demo.svc.cluster.local/" global_service "$a"
    ip="$(cluster_lb_var "$a" ECHO_IP)"
    check "[$a] LoadBalancer IP $ip reachable from the host" "curl http://$ip/" lb_from_host "$a" "$ip"
    while IFS= read -r b; do
      [[ "$a" != "$b" ]] || continue
      ip="$(cluster_lb_var "$b" ECHO_IP)"
      check "[$a -> $b] LoadBalancer IP $ip reachable from a node" "docker exec <$a node> curl http://$ip/" lb_from_node "$a" "$b" "$ip"
      check "[$a -> $b] LoadBalancer IP $ip reachable from a pod" "kubectl -n klu-demo exec deploy/client -- curl http://$ip/" lb_from_pod "$a" "$b" "$ip"
      check "[$a -> $b] pod reaches a pod IP directly" "kubectl -n klu-demo exec deploy/client -- curl http://<pod ip>:8080/" pod_to_pod "$a" "$b"
    done < <(cluster_list)
  done < <(cluster_list)
  ((count == $(defined_clusters | grep -c .))) || return 0
  check "cross-cluster policy permits workload-01 -> restricted in workload-02" "kubectl -n klu-demo exec deploy/client -- curl http://<restricted pod ip>:8080/" policy_allows
  check "cross-cluster policy denies shared-services -> restricted in workload-02" "kubectl -n klu-demo exec deploy/client -- curl http://<restricted pod ip>:8080/" policy_denies
}

# ---- phase 3 -----------------------------------------------------------------------
vault_pod_field() {
  local out
  out="$(kc shared-services -n vault exec "$1" -c vault -- vault status -format=json 2>/dev/null)" || true # vault status exits 2 while sealed and still prints JSON
  jq -er ".$2 | tostring" <<<"$out"
}
vault_pod_unsealed() { [[ "$(vault_pod_field "$1" sealed)" == false && "$(vault_pod_field "$1" type)" == transit ]]; }
vault_voters() { vault_ha operator raft list-peers -format=json | jq -e '[.data.config.servers[] | select(.voter)] | length == 3'; }
pki_issues() {
  local dir
  dir="$(mktmpdir)"
  vault_ha write -format=json pki_int/issue/klu-workloads common_name=verify.klu.local ttl=5m |
    jq -er '.data.certificate, (.data.ca_chain[]? // .data.issuing_ca)' >"$dir/bundle.pem" || return 1
  openssl verify -CAfile "$SECRETS_DIR/pki/klu-root-ca.crt" -untrusted "$dir/bundle.pem" "$dir/bundle.pem"
}
auth_mount() { vault_ha auth list -format=json | jq -e --arg p "k8s-$1/" 'has($p)'; }
onboarded() { kc mgmt -n "$FLEET_NAMESPACE" get configmap "vault-onboarded-$1" -o name; }
sa_login() {
  kc "$1" -n klu-system create token klu-verify --audience vault --duration 10m |
    kc shared-services -n vault exec -i vault-0 -c vault -- \
      sh -c 'IFS= read -r J; vault write -field=token_policies "auth/$1/login" role=verify jwt="$J"' sh "k8s-$1"
}

phase3() {
  local c p
  for p in vault-0 vault-1 vault-2; do
    check "[shared-services] $p unsealed through the transit seal" "kubectl -n vault exec $p -- vault status" vault_pod_unsealed "$p"
  done
  check "[shared-services] three Raft voters" "vault operator raft list-peers" vault_voters
  check "PKI issues from klu-workloads with a chain to 'klu root'" "vault write pki_int/issue/klu-workloads; openssl verify -CAfile .secrets/pki/klu-root-ca.crt" pki_issues
  while IFS= read -r c; do
    check "[$c] auth mount k8s-$c exists" "vault auth list" auth_mount "$c"
    check "[$c] onboarding recorded" "kubectl -n $FLEET_NAMESPACE get configmap vault-onboarded-$c" onboarded "$c"
    check "[$c] a ServiceAccount token logs in to auth/k8s-$c" "kubectl -n klu-system create token klu-verify | vault write auth/k8s-$c/login" sa_login "$c"
  done < <(cluster_list)
}

# ---- phase 4 -----------------------------------------------------------------------
condition_true() { # cluster resource name [namespace]
  local ns=()
  [[ -z "${4:-}" ]] || ns=(-n "$4")
  [[ "$(kc "$1" "${ns[@]+"${ns[@]}"}" get "$2" "$3" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == True ]]
}
demo_cert_chain() {
  local dir
  dir="$(mktmpdir)"
  kc "$1" -n klu-demo get secret klu-demo-tls -o jsonpath='{.data.tls\.crt}' | base64 -d >"$dir/chain.pem"
  openssl verify -CAfile "$SECRETS_DIR/pki/klu-root-ca.crt" -untrusted "$dir/chain.pem" "$dir/chain.pem"
}
demo_secret_matches() {
  [[ "$(kc "$1" -n klu-demo get secret klu-demo -o jsonpath='{.data.message}' | base64 -d)" == "$(vault_ha kv get -field=message secret/klu/demo)" ]]
}

phase4() {
  local c
  while IFS= read -r c; do
    check "[$c] ClusterIssuer klu-vault Ready" "kubectl get clusterissuer klu-vault" condition_true "$c" clusterissuers.cert-manager.io klu-vault
    check "[$c] Certificate klu-demo Ready" "kubectl -n klu-demo get certificate klu-demo" condition_true "$c" certificates.cert-manager.io klu-demo klu-demo
    check "[$c] klu-demo certificate chain validates against the Vault root" "openssl verify -CAfile .secrets/pki/klu-root-ca.crt" demo_cert_chain "$c"
    check "[$c] ClusterSecretStore vault Ready" "kubectl get clustersecretstore vault" condition_true "$c" clustersecretstores.external-secrets.io vault
    check "[$c] ExternalSecret klu-demo Ready" "kubectl -n klu-demo get externalsecret klu-demo" condition_true "$c" externalsecrets.external-secrets.io klu-demo klu-demo
    check "[$c] Secret klu-demo equals secret/klu/demo in Vault" "kubectl -n klu-demo get secret klu-demo; vault kv get secret/klu/demo" demo_secret_matches "$c"
  done < <(cluster_list)
}

store_not_ready() { ! condition_true "$1" clustersecretstores.external-secrets.io vault; }
poke_store() { kc "$1" annotate clustersecretstores.external-secrets.io vault --overwrite "klu.io/verify=$(date +%s)" >/dev/null; }
negative_role() {
  local c=workload-02 rc=0
  vault_ha write "auth/k8s-$c/role/eso" bound_service_account_names=nobody \
    bound_service_account_namespaces=external-secrets audience=vault token_policies=eso-read token_ttl=15m >/dev/null || return 1
  poke_store "$c"
  wait_until "ClusterSecretStore vault in $c to turn not-Ready" 420 10 store_not_ready "$c" || rc=1
  bash "$BOOTSTRAP_DIR/vault-onboard.sh" "$c" >/dev/null || rc=1
  poke_store "$c"
  wait_until "ClusterSecretStore vault in $c to recover" 420 10 condition_true "$c" clustersecretstores.external-secrets.io vault || rc=1
  return "$rc"
}
negative_rotation() {
  local c=workload-01 value rc=0
  value="rotated at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  vault_ha kv put secret/klu/demo message="$value" >/dev/null || return 1
  wait_until "Secret klu-demo in $c to carry the rotated value" 180 10 demo_secret_matches "$c" || rc=1
  vault_ha kv put secret/klu/demo message='hello from klu vault' >/dev/null || rc=1
  return "$rc"
}

phase4_negative() {
  check "[workload-02] a mis-bound Vault role makes the ClusterSecretStore not-Ready, re-onboarding restores it" "vault write auth/k8s-workload-02/role/eso bound_service_account_names=nobody; bootstrap/vault-onboard.sh workload-02" negative_role
  check "[workload-01] a rotated Vault value reaches Secret klu-demo within the refresh interval" "vault kv put secret/klu/demo" negative_rotation
}

# ---- phase 5 -----------------------------------------------------------------------
vm_get() { # path-and-query
  vault_ha kv get -field=password secret/klu/vm | sed 's/^/user = "klu:/; s/$/"/' |
    curl -fsS --max-time 10 --cacert "$SECRETS_DIR/pki/klu-root-ca.crt" -K - "https://$(lb_var VM_IP):8428$1"
}
vm_has_cluster() { vm_get /api/v1/label/cluster/values | jq -e --arg c "$1" '.data | index($c) != null'; }
vm_has_series() { vm_get /api/v1/label/__name__/values | jq -e --arg p "$1" '[.data[] | select(startswith($p))] | length > 0'; }
vm_rejects_anonymous() {
  [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert "$SECRETS_DIR/pki/klu-root-ca.crt" "https://$(lb_var VM_IP):8428/api/v1/labels")" == 401 ]]
}
hubble_via_relay() {
  local ip
  ip="$(kc "$1" -n kube-system get svc hubble-relay -o jsonpath='{.spec.clusterIP}')"
  [[ -n "$(kc "$1" -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$ip:80" --last 5)" ]]
}
grafana_up() { curl -fsS --max-time 10 "http://$(lb_var GRAFANA_IP)/api/health" | jq -e '.database == "ok"'; }

phase5() {
  local c p
  check "VictoriaMetrics rejects unauthenticated queries" "curl https://$(lb_var VM_IP):8428/api/v1/labels" vm_rejects_anonymous
  while IFS= read -r c; do
    check "[$c] present as a cluster label in VictoriaMetrics" "curl https://$(lb_var VM_IP):8428/api/v1/label/cluster/values" vm_has_cluster "$c"
    check "[$c] Hubble server certificate issued by Vault is Ready" "kubectl -n kube-system get certificate hubble-server-certs" condition_true "$c" certificates.cert-manager.io hubble-server-certs kube-system
    check "[$c] hubble observe through the relay" "kubectl -n kube-system exec ds/cilium -- hubble observe --server <relay>:80 --last 5" hubble_via_relay "$c"
  done < <(cluster_list)
  for p in cilium_ hubble_ certmanager_ externalsecret_ vault_; do
    check "series ${p}* present in VictoriaMetrics" "curl https://$(lb_var VM_IP):8428/api/v1/label/__name__/values" vm_has_series "$p"
  done
  check "Grafana healthy at $(lb_var GRAFANA_IP)" "curl http://$(lb_var GRAFANA_IP)/api/health" grafana_up
}

# ---- doctor ------------------------------------------------------------------------
doctor() {
  local c
  printf '== containers\n'
  docker ps -a --filter "network=$DOCKER_NETWORK" --format '{{.Names}}\t{{.Status}}' || true # informational only
  printf '\n== recorded phase %s, enabled clusters: %s, LB_MODE %s, ROUTING_MODE %s\n' \
    "$(current_phase)" "${ENABLED_CLUSTERS:-none}" "$LB_MODE" "$ROUTING_MODE"
  if [[ -f "$(kubeconfig_path mgmt)" ]]; then
    printf '\n== clusters and machines\n'
    kc mgmt -n "$FLEET_NAMESPACE" get clusters.cluster.x-k8s.io,machines.cluster.x-k8s.io 2>&1 || true # informational only
    printf '\n== Flux objects\n'
    kc mgmt -n "$FLEET_NAMESPACE" get ocirepositories.source.toolkit.fluxcd.io,kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io 2>&1 || true # informational only
  fi
  if container_exists "$FRR_NAME"; then
    printf '\n== FRR\n'
    docker exec "$FRR_NAME" vtysh -c 'show bgp summary' 2>&1 || true # informational only
  fi
  while IFS= read -r c; do
    [[ -f "$(kubeconfig_path "$c")" ]] || continue
    printf '\n== %s nodes\n' "$c"
    kc "$c" get nodes -o wide 2>&1 || true # informational only
  done < <(defined_clusters)
}

emit_json() {
  jq -R -s '[split("\n")[] | select(length > 0) | split("\t") | {status: .[0], check: .[1], command: .[2]}]' "$RESULTS"
}

main() {
  local target=all phase
  while (($# > 0)); do
    case "$1" in
      -h | --help)
        usage
        return 0
        ;;
      --json) JSON=1 ;;
      --negative) NEGATIVE=1 ;;
      phase[0-5] | all | doctor) target=$1 ;;
      *) die "unknown argument '$1' (see --help)" ;;
    esac
    shift
  done
  need docker kubectl jq curl
  if [[ "$target" == doctor ]]; then
    doctor
    return 0
  fi
  need cilium openssl base64
  if [[ "$target" == all ]]; then phase="$(current_phase)"; else phase="${target#phase}"; fi
  valid_phase "$phase" || die "no phase recorded in .state/phase: run make up first or name a phase"
  [[ -f "$(kubeconfig_path mgmt)" ]] || die "no management kubeconfig (.secrets/kubeconfigs/mgmt): run make up"

  phase1 "$phase"
  ((phase < 2)) || phase2
  ((phase < 3)) || phase3
  ((phase < 4)) || phase4
  ((phase < 5)) || phase5
  if ((NEGATIVE == 1 && phase >= 4)); then
    phase4_negative
  fi

  ((JSON == 0)) || emit_json
  if ((FAILS > 0)); then
    ((JSON == 1)) || printf 'verify: %d check(s) failed\n' "$FAILS"
    return 1
  fi
  ((JSON == 1)) || printf 'verify: all checks passed (phase %s)\n' "$phase"
}

main "$@"
