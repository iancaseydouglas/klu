# Runbook

All commands run from the repository root. `K=.secrets/kubeconfigs`.

## First build

```bash
make tools-runtime tools-static
make host-sysctl                 # prints; SUDO_OK=1 applies
make preflight
make phase1 && make verify-phase1 && make resources
make phase2 && make host-routes && make verify-phase2 && make resources
make phase3 && make verify-phase3 && make resources
make phase4 && make verify-phase4 && make resources
make phase5 && make verify-phase5 && make resources
```

`make up` does all five in one go. A failed step prints `FAILED at step: <name>`; fix the cause and run
the same target again.

## Changing the fleet

Edit manifests, then `make static && make push`. Flux picks the new artifact up within a minute
(`OCIRepository klu`, tag `dev`). To see what Flux thinks:

```bash
kubectl --kubeconfig $K/mgmt -n fleet get ocirepositories,kustomizations,helmreleases
kubectl --kubeconfig $K/mgmt -n fleet describe kustomization workload-01-cilium-config
```

Changing a value in `config/klu.env` or a control-plane endpoint: `make vars-sync` (it requests a
reconciliation of every Kustomization when `klu-vars` changes).

## Where things wait

| Not Ready | Waiting for | Unblock |
|---|---|---|
| `HelmRelease <c>-cilium` (values key CP_HOST not found) | the control-plane endpoint in `klu-vars-<c>` | `make vars-sync` |
| `<c>-cluster-ready` | Cluster API to initialise the control plane | `kubectl -n fleet describe cluster <c>` |
| `<c>-mesh-ready` | `clustermesh-apiserver` Deployment (needs the LB pool from `<c>-cilium-config`) | check `<c>-cilium-config` |
| `shared-services-vault-ready` | three unsealed Vault pods | `make unseal-transit`, `make vault` |
| `<c>-vault-onboarded` | ConfigMap `fleet/vault-onboarded-<c>` | `make vault-onboard CLUSTER=<c>` |
| `<c>-cert-manager-config`, `<c>-external-secrets-config` | the auth mount and roles in Vault | `make vault-onboard CLUSTER=<c>` |

## Demos

**BGP sessions and failover.**

```bash
docker exec klu-frr vtysh -c 'show bgp summary'
docker exec klu-frr vtysh -c 'show ip route bgp'
KUBECONFIG=$K/workload-01 cilium bgp peers
docker stop klu-frr              # sessions drop after the 9 s hold time; LB IPs become unreachable across clusters
docker start klu-frr             # sessions re-establish without manual steps; make verify-phase2 passes again
```

With graceful restart the Cilium side keeps its routes for 120 s. While FRR is down the mesh control plane
(which rides on LoadBalancer IPs) is partitioned too: `cilium clustermesh status` degrades.

**The static route is what carries traffic** (bgp mode).

```bash
docker exec workload-01-<node> ip route del 10.251.0.0/16     # sessions stay Established, the LB IP of another cluster stops answering
```

`klu-lb-routes` puts the route back within 30 seconds.

**Global service and affinity.**

```bash
kubectl --kubeconfig $K/workload-01 -n klu-demo exec deploy/client -- curl -s http://echo-global.klu-demo.svc.cluster.local/
kubectl --kubeconfig $K/workload-01 -n klu-demo annotate service echo-global service.cilium.io/affinity=remote --overwrite
```

**Cross-cluster policy.** `restricted` in every cluster accepts only `app=client` pods of cluster
`workload-01` (`CiliumNetworkPolicy restricted-from-workload-01`). `make verify-phase2` shows one permitted
and one denied path.

**Vault node loss.**

```bash
kubectl --kubeconfig $K/shared-services -n vault delete pod vault-1     # rejoins and unseals through Transit unaided
kubectl --kubeconfig $K/shared-services -n vault exec vault-0 -- vault status
```

**Transit loss and recovery.**

```bash
kubectl --kubeconfig $K/mgmt -n vault-transit delete pod vault-transit-0   # comes back sealed (same PVC)
make unseal-transit
```

While the Transit Vault is sealed, running HA Vault pods keep serving; a restarted one stays sealed.

**Rotation and mis-binding.** `bash bootstrap/verify.sh phase4 --negative` rotates `secret/klu/demo` and
checks the Secret follows, then mis-binds the `eso` role of `workload-02`, expects the ClusterSecretStore
to go not-Ready, and restores it.

**Certificate renewal under load.** The VictoriaMetrics listener certificate lives 72 h and is renewed
24 h before expiry. To exercise it now: `kubectl --kubeconfig $K/shared-services -n observability delete secret vm-tls`
(cert-manager re-issues it) and watch `vm_rows_inserted_total` in Grafana keep rising.

## Observability

- Grafana: `http://10.251.1.31/` (bgp mode). User and password are in Vault at `secret/klu/vm`
  (`username`, `password`).
- VictoriaMetrics: `https://10.251.1.30:8428`, basic auth with the same credentials, CA
  `.secrets/pki/klu-root-ca.crt`.
- The Flux dashboard has no data: the Flux controllers on `klu-mgmt` are not scraped.

## Teardown

```bash
make down                 # everything except the registry cache volume and .secrets/
make down PURGE_CACHE=1   # also the cache
make purge-secrets        # asks for the word "purge"
```

`down` matches containers by name and the `io.klu.managed=true` label, the Cluster API node containers by
their `io.x-k8s.kind.cluster` label, and never runs a prune command.

## Troubleshooting

Where a build is most likely to go wrong. Each item names the command that shows the cause.

1. **Reaching child API servers from `klu-mgmt` pods.** Flux talks to `https://<cluster>-lb IP:6443` from
   the kindnet pod network. `kubectl -n fleet describe helmrelease workload-01-cilium`.
2. **containerd mirror path in Cluster API nodes.** The ClusterClass writes `hosts.toml` files under
   `/etc/containerd/certs.d`; the node image must have `config_path` pointing there.
   `docker exec workload-01-<node> crictl info | grep -A3 registry`; `curl -s http://127.0.0.1:5000/v2/_catalog`.
3. **Zot image entrypoint and config path.** `docker logs klu-zot`.
4. **`customImage` with a digest** in `DevMachineTemplate`. `kubectl -n fleet describe devmachine`.
5. **Health of `Cluster` objects.** `<c>-cluster-ready` uses a CEL expression on the
   `ControlPlaneInitialized` condition. `kubectl -n fleet get cluster <c> -o yaml`.
6. **FRR JSON field names** used by `verify.sh` (`.ipv4Unicast.peers[].state`).
   `docker exec klu-frr vtysh -c 'show bgp summary json'`.
7. **`curl` in the node image and the busybox `ip` applet** (node-originated probes, `klu-lb-routes`).
   `kubectl -n kube-system logs ds/klu-lb-routes`.
8. **Transit seal with `VAULT_ADDR` set by the chart.** The seal stanza sets `address` explicitly; if
   vault-0 tries to unseal against itself, `kubectl -n vault logs vault-0` shows `127.0.0.1:8200`.
9. **cert-manager and ESO token audiences.** The Vault roles expect audience `vault`.
   `kubectl describe clusterissuer klu-vault`, `kubectl describe clustersecretstore vault`.
10. **Optional values ConfigMaps of the Cilium release** (mesh, Hubble). If the release does not pick up
    a new ConfigMap by itself: `kubectl -n fleet annotate helmrelease <c>-cilium reconcile.fluxcd.io/requestedAt=$(date +%s) --overwrite`.
11. **Hubble certificates moving from Helm-generated to cert-manager** in phase 5: the Secrets are
    recreated; a stuck agent needs `kubectl -n kube-system rollout restart ds/cilium`.
