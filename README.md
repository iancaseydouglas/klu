
<h1 align="center">klu</h1>


<p align="center">
  <img src="docs/assets/klu-logo.svg" width="384" alt="korb">
</p>

<h3 align="center">klu is a multi-cluster Kubernetes control platform that runs anywhere.</h3>

<br>
Because it is built on Cluster API, the same control cluster that runs locally can also create clusters on bare metal, AWS, AKS or GKE.

<br>
<br>

One command sets up Cluster API, GitOps, a service mesh, BGP, Vault PKI and fleet-wide observability, all working together.



- **One control cluster for any infrastructure:** a kind management cluster runs Cluster API and Flux. Locally it uses the Docker provider to create a shared-services cluster and two workload clusters. Switch to another Cluster API provider and the same control cluster creates clusters on bare metal, AWS, AKS or GKE.
- **Composable and driven by config:** each part (networking, secrets, PKI, observability) is a separate building block. You describe the fleet in config, and klu builds it, so you can add, remove or change parts without rewriting the platform.
- **GitOps without GitHub:** Flux configures every cluster from OCI artifacts in a local registry, so nothing depends on GitHub or the internet.
- **Cilium ClusterMesh:** pods connect directly across clusters, and services can be global.
- **BGP peering:** the clusters peer with a router container that advertises service IPs, just as a top-of-rack switch would.
- **Vault as the root of trust:** a three-node Raft cluster is auto-unsealed through Transit and set up with no manual steps. It provides PKI and secrets for the whole fleet.
- **Per-cluster auth:** in each cluster, cert-manager and External Secrets log in to Vault through that cluster's own Kubernetes auth.
- **Central observability:** a VictoriaMetrics/Grafana hub collects metrics and Hubble flow data from every cluster over TLS issued by Vault.


Day-two procedures and demos are in [docs/runbook.md](docs/runbook.md).

## Topology



<img src="docs/assets/klu-infographic.webp" alt="klu">

The Nodes column is control plane + workers. Each Cluster API cluster also has one HAProxy load-balancer
container in front of its API server.

| Cluster | Role | Nodes | Cilium id | Pods | Services | ASN | LB pool (bgp mode) |
|---|---|---|---|---|---|---|---|
| `klu-mgmt` (kind) | Cluster API, Flux, Transit unsealer | 1 | n/a | 10.244.0.0/16 | 10.96.0.0/16 | none | none |
| `shared-services` | Vault HA, observability hub | 1 + 3 | 1 | 10.11.0.0/16 | 10.111.0.0/16 | 65001 | 10.251.1.0/24 |
| `workload-01` | demo workloads | 1 + 1 | 2 | 10.12.0.0/16 | 10.112.0.0/16 | 65002 | 10.251.2.0/24 |
| `workload-02` | demo workloads | 1 + 1 | 3 | 10.13.0.0/16 | 10.113.0.0/16 | 65003 | 10.251.3.0/24 |

All containers sit on one Docker bridge network `kind` (`10.250.0.0/16`, dynamic addresses only from
`10.250.0.0/17`). `klu-zot` is `10.250.128.2:5000`, `klu-frr` (AS 65000) is `10.250.128.3`.
Every number lives in `config/klu.env`; a static test fails if any manifest disagrees with it.

## Prerequisites

- Windows 11 with WSL2, a distro with **systemd enabled** and **Docker Engine installed inside the distro**.
  Docker Desktop is not supported: its VM hides container IPs from WSL, which breaks node routes, host
  routes and every direct-IP assumption. `make preflight` detects it and fails.
- About 19 GiB steady state, 26 GiB during bring-up. `%UserProfile%\.wslconfig`:

  ```
  [wsl2]
  memory=40GB
  processors=<logical cores - 2, at least 8>
  swap=8GB
  vmIdleTimeout=3600000
  [experimental]
  autoMemoryReclaim=gradual
  sparseVhd=true
  ```

  Then `wsl --shutdown`, wait a few seconds, start the distro again. Preflight requires 30 GiB available
  memory and 60 GB free on Docker's data root (`MIN_MEM_GIB`, `MIN_DISK_GB` override both).
- Sysctls: `make host-sysctl` prints the commands and applies them only with `SUDO_OK=1`.
- Tools: `make tools-runtime` (kubectl, kind, clusterctl, cilium) and `make tools-static` (helm, flux,
  kustomize, kubeconform, yq, shellcheck, yamllint, gitleaks, bats) install pinned, checksum-verified
  binaries into `.bin/`. Also needed from the distro: `jq`, `openssl`, `curl`, `git`, `python3` with PyYAML.
- Custom kernel: if preflight reports a missing Cilium kernel option, build a WSL kernel with it and point
  `kernel=` in `.wslconfig` at the image; options reported as `=m` go into `loadKernelModules=`.

## Use

```bash
make preflight        # read-only host checks
make up               # phases 1-5; or one at a time: make phase1 ... make phase5
make host-routes      # bgp mode: WSL route to the LoadBalancer range (sudo, asks first)
make verify           # live acceptance checks for the phase that is up
make doctor           # containers, clusters, Flux objects at a glance
make down             # remove everything (the registry cache volume is kept; PURGE_CACHE=1 drops it)
```

Every script is idempotent and safe to interrupt and re-run; each prints `changed:` or `unchanged:` per
step. Kubeconfigs are written to `.secrets/kubeconfigs/<cluster>`, never to `~/.kube`:

```bash
kubectl --kubeconfig .secrets/kubeconfigs/mgmt -n fleet get kustomizations,helmreleases
kubectl --kubeconfig .secrets/kubeconfigs/workload-01 get nodes
```

| Phase | Adds | Gate |
|---|---|---|
| 1 | network, Zot, `klu-mgmt`, Cluster API, Flux, `workload-01` with Cilium | `make verify-phase1` |
| 2 | FRR + BGP, `shared-services`, `workload-02`, ClusterMesh, demo workloads | `make verify-phase2` |
| 3 | Transit Vault, HA Vault, PKI, per-cluster Kubernetes auth | `make verify-phase3` |
| 4 | cert-manager and External Secrets in every cluster | `make verify-phase4` |
| 5 | VictoriaMetrics + Grafana hub, vmagent spokes, Hubble relay on Vault certificates | `make verify-phase5` |

After each phase save `make resources` output; it lands in `docs/measured/phase-N.txt` and replaces the
estimates in the spec with measurements.

## How it fits together

- **One Flux, many clusters.** Every Flux object lives in namespace `fleet` on `klu-mgmt`. Helm charts
  reach a child cluster through a `HelmRelease` with `kubeConfig`, raw manifests through a `Kustomization`
  with `kubeConfig`; both use the `<cluster>-kubeconfig` Secret that Cluster API writes. Because all of
  them are in one namespace, `dependsOn` orders work across clusters.
- **Source.** `make push` publishes `clusters/`, `infrastructure/` and `cluster-classes/` as an OCI
  artifact to Zot (`klu/fleet:dev`) and the pinned charts to `klu/charts/*`. Zot is also the pull-through
  cache for docker.io, ghcr.io, quay.io and registry.k8s.io.
- **Phases** are directories: `klu-root` applies `klu-fleet`, whose path is
  `clusters/local/mgmt/phase${KLU_PHASE}`; each cluster gets a `<cluster>-stack` Kustomization whose path
  is `clusters/local/stack/phase${KLU_PHASE}` and which is instantiated with `CLUSTER=<name>`.
- **Runtime inputs.** `bootstrap/vars-sync.sh` writes the ConfigMaps `klu-vars` and `klu-vars-<cluster>`
  (phase, LB mode, reserved IPs, control-plane endpoints, CA bundles). They are the only values that are
  not in git, and Flux substitutes them at apply time.
- **Host-side steps** that cannot be declarative are scripts: seeding the CAs, initialising and unsealing
  the Transit Vault, bootstrapping the HA Vault, onboarding each cluster's Kubernetes auth. Flux waits
  for them through gate Kustomizations (for example `<cluster>-vault-onboarded`).

## BGP, stated honestly

Cilium's BGP Control Plane advertises routes; it does not program the datapath. Every node of every
cluster peers with FRR and advertises its Pod CIDR and LoadBalancer IPs, and FRR installs the `/32`s. That
alone does not make a LoadBalancer IP reachable from another cluster, because nodes send unknown
destinations to the Docker bridge gateway, not to FRR. Reachability is made real by one static route per
node, `10.251.0.0/16 via 10.250.128.3`, maintained by the `klu-lb-routes` DaemonSet. BGP here demonstrates
route exchange, ECMP and failover; the node routes carry the traffic. Pod-to-pod traffic across clusters
uses ClusterMesh over VXLAN and never depends on BGP.

`LB_MODE=l2 make up` is the fallback: the pools move into the bridge subnet (`10.250.200.0/24`), Cilium L2
announcements answer ARP, and `klu-lb-routes` is not deployed. BGP sessions stay up but stop carrying
traffic. The mode is fixed when the fleet is built (reserved IPs and certificate SANs depend on it);
switching means `make down` first.

## Reboot means rebuild

Cluster API's Docker provider gives node and load-balancer containers dynamic IPs, and Docker re-allocates
them on every start. After a host or WSL restart the control-plane endpoints and the Transit address can
change and nothing repairs that. Run `make down && make up`; with a warm registry cache the target is
20 minutes. Faster paths:

- `make down-clusters` then `make up`: only the three Cluster API clusters are rebuilt. shared-services
  gets a fresh Vault; the Transit key survives.
- `make recover`: only if the `klu-mgmt` node container alone restarted. It re-exports the kubeconfig,
  unseals the Transit Vault and re-syncs the variables.

If `klu-mgmt` is deleted, the Transit key is gone and the HA Vault cannot be unsealed again. That is the
blast-radius lesson of a Transit seal, not a defect.

## Secrets

`.secrets/` (git-ignored, mode 700) holds the lab CA, the Cilium CA, the Transit unseal key and root token,
the HA Vault recovery key and root token, the exported PKI CA files and the kubeconfigs. Nothing under it
is pushed to the registry or committed. Scripts log paths, never values; tokens reach `vault` inside the
pods on stdin, not through argv. `make purge-secrets` deletes the directory after a typed confirmation.

## Conscious simplifications

Lab only. Each of these is a decision, not an oversight:

- Vault with one recovery share and a root token on disk.
- A long-lived token-reviewer ServiceAccount token per cluster (alternative: client JWT as reviewer).
- Plain HTTP to the registry inside the bridge network; the registry is published only on `127.0.0.1`.
- BGP without MD5; FRR runs with `NET_ADMIN`, `NET_RAW` and `SYS_ADMIN`.
- `klu-lb-routes` runs on the host network with `NET_ADMIN` (all other capabilities dropped, read-only
  root filesystem, image pinned by digest).
- One control-plane replica per cluster; one replica of the Cilium operator and of clustermesh-apiserver.
- The Hubble relay serves its clients without TLS inside the cluster; relay-to-agent traffic is mTLS with
  Vault-issued certificates.

## Static validation

`make static` needs no Docker. It runs yamllint, shellcheck, `kustomize build` on every kustomization, an
offline model of the Flux tree for every phase and both LB modes (`tests/static/fleet.py`), `helm template`
for every HelmRelease with its merged values, `kubeconform -strict` against schemas generated from the
pinned CRDs, the dependency-graph rules, the address-plan and version-agreement tests, the artifact and
secret-handling rules, the bats tests of the scripts (with PATH-shimmed tools) and gitleaks on the tree and
the history. It needs network access the first time to fetch the pinned charts and CRD sources into
`tests/.cache/`.

## Layout

```
config/            address plan, version pins, tool and chart locks, kind, Zot, FRR, containerd mirrors
bootstrap/         host-side scripts (lib/common.sh is sourced by all of them)
cluster-classes/   ClusterClass docker-base and its templates
clusters/local/    mgmt entry points and phases, the per-cluster stack, one directory per cluster
infrastructure/    what the stack applies: Helm releases and manifests per component
tests/             static gates, bats tests, fixtures
docs/              SPEC, decisions, runbook, measured resource snapshots
```
