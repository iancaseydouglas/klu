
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
- **Control cluster first, clusters opt-in:** `make control` brings up only the control cluster with Cluster API and Flux. Which workload clusters exist is one config value (`ENABLED_CLUSTERS`) or one parameter.
- **BGP peering and native routing:** every node peers with a router container, just as it would with a top-of-rack switch. The router learns pod and service routes over BGP and carries pod traffic between nodes and clusters without a tunnel. Cilium replaces kube-proxy and masquerades in eBPF. VXLAN is one switch away.
- **Vault as the root of trust:** a three-node Raft cluster is auto-unsealed through Transit and set up with no manual steps. It provides PKI and secrets for the whole fleet.
- **Per-cluster auth:** in each cluster, cert-manager and External Secrets log in to Vault through that cluster's own Kubernetes auth.
- **Central observability:** a VictoriaMetrics/Grafana hub collects metrics and Hubble flow data from every cluster over TLS issued by Vault.


Day-two procedures and demos are in [docs/runbook.md](docs/runbook.md). [korb](../korb) diagnoses the fleet: `make diagnose`.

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
All pod CIDRs sit inside `POD_SUPERNET` (`10.8.0.0/13`). Every number lives in `config/klu.env`; a static test
fails if any manifest disagrees with it.

## Prerequisites

klu runs on **Windows 11 with WSL2** and on **native Linux** (Debian 12 or later and its derivatives).
`make preflight` detects which one it is on.

Both:

- **Docker Engine** on the host itself, with your user in the `docker` group. Docker Desktop is not
  supported: its VM hides container IPs from the host, which breaks node routes, host routes and every
  direct-IP assumption. `make preflight` detects it and fails.
- cgroup v2 and a kernel of 5.10 or later with the Cilium options (preflight lists any that are missing).
- About 19 GiB steady state and 26 GiB during bring-up for the full fleet. Preflight requires 30 GiB
  available memory and 60 GB free on Docker's data root (`MIN_MEM_GIB`, `MIN_DISK_GB` in `config/klu.env`).
  The control cluster alone, or one workload cluster, needs far less: lower both values to match.
- Sysctls: `make host-sysctl` prints the commands and applies them only with `SUDO_OK=1`.
- Tools: `make tools-runtime` (kubectl, kind, clusterctl, cilium) and `make tools-static` (helm, flux,
  kustomize, kubeconform, yq, shellcheck, yamllint, gitleaks, bats) install pinned, checksum-verified
  binaries into `.bin/`. Also needed from the distribution:
  `sudo apt install jq openssl curl git python3 python3-yaml`.

WSL2 only:

- A distro with **systemd enabled** (`systemd=true` under `[boot]` in `/etc/wsl.conf`) and Docker Engine
  installed inside the distro.
- `%UserProfile%\.wslconfig`:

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

  Then `wsl --shutdown`, wait a few seconds, start the distro again.
- Custom kernel: if preflight reports a missing Cilium kernel option, build a WSL kernel with it and point
  `kernel=` in `.wslconfig` at the image; options reported as `=m` go into `loadKernelModules=`.

Native Linux only:

- Install Docker Engine from Docker's apt repository (`docker-ce`), not Docker Desktop for Linux.
- Kernel options reported as `=m` are loaded with `modprobe`; list them in `/etc/modules-load.d/klu.conf`
  to keep them across reboots.
- A host firewall that filters the `FORWARD` chain or bridged traffic (`br_netfilter`) must let containers
  on the `kind` bridge talk to each other with pod and LoadBalancer addresses.

## Use

```bash
make preflight        # read-only host checks
make control          # the control cluster only: registry, kind, Cluster API, Flux
make up               # up to UP_PHASE with ENABLED_CLUSTERS; or one phase at a time: make phase1 ... make phase5
make host-routes      # bgp mode: host route to the LoadBalancer range (sudo, asks first)
make verify           # live acceptance checks for the phase that is up
make doctor           # containers, clusters, Flux objects at a glance
make diagnose         # korb findings for the control cluster and every enabled cluster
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
| 0 | network, Zot, `klu-mgmt`, Cluster API, Flux: the control cluster, no workload cluster | `make verify` |
| 1 | FRR, `workload-01` with Cilium, its BGP peering and node routes | `make verify-phase1` |
| 2 | the other enabled clusters, ClusterMesh, demo workloads | `make verify-phase2` |
| 3 | Transit Vault, HA Vault, PKI, per-cluster Kubernetes auth | `make verify-phase3` |
| 4 | cert-manager and External Secrets in every cluster | `make verify-phase4` |
| 5 | VictoriaMetrics + Grafana hub, vmagent spokes, Hubble relay on Vault certificates | `make verify-phase5` |

## Configuration

Every option of a bring-up is a value in `config/klu.env`. An environment variable of the same name
overrides the file for one run, so `make up ENABLED_CLUSTERS="workload-01"` and
`ROUTING_MODE=vxlan make up` both work; `bootstrap/up.sh` also takes `--phase`, `--clusters` and
`--control-only`. `make up` records the phase, the enabled clusters and both modes in `.state/`, and every
later command (`verify`, `vars-sync`, `doctor`, `diagnose`) uses the recorded values.

| Value | Default | Meaning |
|---|---|---|
| `UP_PHASE` | `5` | the phase `make up` builds to; `0` is the control cluster only |
| `ENABLED_CLUSTERS` | all three | the clusters to create, a subset of `CLUSTERS`; `none` or empty for no cluster |
| `LB_MODE` | `bgp` | `bgp` or `l2`: how LoadBalancer IPs are reached |
| `ROUTING_MODE` | `native` | `native` (pod routes over BGP through FRR, no tunnel) or `vxlan` |
| `AUTO_DIRECT_NODE_ROUTES` | `false` | native mode: `true` lets Cilium install node-to-node pod routes itself and leaves FRR only the traffic between clusters |
| `BPF_MASQUERADE` | `true` | native mode: masquerade in eBPF instead of iptables |
| `BPF_HOST_ROUTING` | `false` | native mode: `true` also bypasses netfilter in the node; see below before turning it on |
| `HOST_ROUTES` | `0` | `1` applies the host route at the end of `make up` (sudo, asks first) |
| `MIN_MEM_GIB`, `MIN_DISK_GB` | `30`, `60` | what preflight requires |
| `T_NODE`, `T_ROLLOUT`, `T_CLUSTER`, `T_FLUX`, `T_SHORT` | seconds | wait budgets |
| `KORB_DIR` | `../korb` | the korb checkout `make diagnose` uses |

The address plan (`CLUSTERS`, CIDRs, ASNs, reserved IPs) is in the same file. A cluster named in
`CLUSTERS` is defined; only the ones in `ENABLED_CLUSTERS` are created. Dropping a cluster from
`ENABLED_CLUSTERS` and running `make up` deletes it. Phases 3 to 5 need `shared-services` (Vault and
the observability hub live there); without it `make up` stops at phase 2. `LB_MODE` and `ROUTING_MODE`
are fixed when the fleet is built; changing either means `make down` first.

```bash
make control                                  # control cluster, nothing else
make up ENABLED_CLUSTERS="workload-01"        # add one cluster (phases 1-2)
make up                                       # the whole fleet from config/klu.env
make up ENABLED_CLUSTERS="shared-services workload-01"   # workload-02 is deleted again
```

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
- **Clusters are switches.** Each defined cluster has a `<cluster>-cluster` Kustomization whose path is
  `clusters/local/${CLUSTER_DIR_<CLUSTER>}`: the cluster's own directory when it is enabled, an empty
  placeholder (`clusters/local/disabled`) when it is not. Flux prunes a cluster that is switched off.
- **Runtime inputs.** `bootstrap/vars-sync.sh` writes the ConfigMaps `klu-vars` and `klu-vars-<cluster>`
  (phase, enabled clusters, LB and routing mode, reserved IPs, control-plane endpoints, CA bundles). They are the only values that are
  not in git, and Flux substitutes them at apply time.
- **Host-side steps** that cannot be declarative are scripts: seeding the CAs, initialising and unsealing
  the Transit Vault, bootstrapping the HA Vault, onboarding each cluster's Kubernetes auth. Flux waits
  for them through gate Kustomizations (for example `<cluster>-vault-onboarded`).

## BGP and routing, stated honestly

Cilium's BGP Control Plane advertises routes; it does not install the routes it learns. Two Cilium nodes
that peer with each other gain nothing, so a node-to-node BGP mesh cannot carry pod traffic. What can is a
router that holds the routes, which is how a real fabric works: nodes send to the top-of-rack switch, and
the switch knows every pod CIDR from BGP.

`klu-frr` is that switch. Every node of every cluster peers with it and advertises its pod CIDR and its
LoadBalancer IPs; FRR installs them. Nodes send unknown destinations to the Docker bridge gateway, not to
FRR, so each node also carries static routes via `10.250.128.3`, maintained by the `klu-lb-routes`
DaemonSet:

| Route on every node | Present when | Carries |
|---|---|---|
| `10.251.0.0/16` | `LB_MODE=bgp` | LoadBalancer IPs of every cluster |
| `10.8.0.0/13` | `ROUTING_MODE=native` | pod traffic to other nodes and other clusters |

**`ROUTING_MODE=native` (default).** Cilium runs `routingMode: native` with `ipv4NativeRoutingCIDR` set to
the pod supernet. A packet for a pod on another node goes node, FRR, node, unencapsulated and with its pod
source address, inside one cluster and across clusters, so ClusterMesh needs no tunnel either. There is no
kube-proxy, service load-balancing is eBPF, and masquerading is eBPF (`bpf.masquerade`). FRR is in the
data path: stop it and pods on different nodes lose each other until it is back. Set
`AUTO_DIRECT_NODE_ROUTES=true` to let Cilium install direct routes between the nodes of a cluster (they
share one L2 segment); FRR then carries only traffic between clusters.

**What "no iptables" means here.** kube-proxy and its chains are gone and Cilium's NAT is eBPF, but nodes
are not free of iptables: Cilium still installs a few rules of its own, and by default forwarded packets
still pass through the node's netfilter hooks (`bpf.hostLegacyRouting: true`). `BPF_HOST_ROUTING=true`
removes that last step, and on Docker-container nodes it breaks DNS: CoreDNS forwards to Docker's
embedded resolver through a DNAT rule that eBPF host routing skips (cilium/cilium#32489). Turn it on only
together with a fixed CoreDNS forwarder. The kind control cluster runs kindnet and kube-proxy; it has one
node and no workloads of its own.

**`ROUTING_MODE=vxlan`.** Pod traffic between nodes and clusters is VXLAN-encapsulated and never depends
on BGP or FRR; BGP then only demonstrates route exchange, ECMP and failover for LoadBalancer IPs.

**`LB_MODE=l2`** is the fallback for a host where routing through FRR does not work:
`LB_MODE=l2 ROUTING_MODE=vxlan make up`. The pools move into the bridge subnet (`10.250.200.0/24`), Cilium
L2 announcements answer ARP, and `klu-lb-routes` is not deployed. BGP sessions stay up but carry no
traffic. Native routing needs `LB_MODE=bgp`.

Native routing has passed the static gates only. The first live `make phase1 && make verify-phase1` is the
real test; if it fails, record what the checks showed in `docs/decisions/` and build with
`ROUTING_MODE=vxlan`.

## Reboot means rebuild

Cluster API's Docker provider gives node and load-balancer containers dynamic IPs, and Docker re-allocates
them on every start. After a host or WSL restart the control-plane endpoints and the Transit address can
change and nothing repairs that. Run `make down && make up`; with a warm registry cache the target is
20 minutes. Faster paths:

- `make down-clusters` then `make up`: only the Cluster API clusters are rebuilt. shared-services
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
- One FRR container forwards all pod traffic between nodes in native mode: a single point of failure and
  an extra hop, as a single top-of-rack switch would be.
- `klu-lb-routes` runs on the host network with `NET_ADMIN` (all other capabilities dropped, read-only
  root filesystem, image pinned by digest).
- One control-plane replica per cluster; one replica of the Cilium operator and of clustermesh-apiserver.
- The Hubble relay serves its clients without TLS inside the cluster; relay-to-agent traffic is mTLS with
  Vault-issued certificates.

## Static validation

`make static` needs no Docker. It runs yamllint, shellcheck, `kustomize build` on every kustomization, an
offline model of the Flux tree for every phase from 0 to 5, both LB modes, both routing modes and a
one-cluster fleet (`tests/static/fleet.py`), `helm template`
for every HelmRelease with its merged values, `kubeconform -strict` against schemas generated from the
pinned CRDs, the dependency-graph rules, the address-plan and version-agreement tests, the artifact and
secret-handling rules, the bats tests of the scripts (with PATH-shimmed tools) and gitleaks on the tree and
the history. It needs network access the first time to fetch the pinned charts and CRD sources into
`tests/.cache/`.

## Layout

```
config/            klu.env (bring-up options and address plan), version pins, tool and chart locks, kind, Zot, FRR, containerd mirrors
bootstrap/         host-side scripts (lib/common.sh is sourced by all of them)
cluster-classes/   ClusterClass docker-base and its templates
clusters/local/    mgmt entry points, phases and cluster switches, the per-cluster stack, one directory per cluster
infrastructure/    what the stack applies: Helm releases and manifests per component
korb/              klu's korb layer: fixes that name klu's own commands
tests/             static gates, bats tests, fixtures
docs/              SPEC, decisions, runbook, measured resource snapshots
```
