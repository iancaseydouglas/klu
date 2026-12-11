# klu — design spec (revision 2)

Status: draft for build · Date: 2026-12-10 · Owner: Ian Douglas
Repo name: `klu` · Audience: senior platform engineer (no hand-holding below)

> This file is written to be copied into the repo as `docs/SPEC.md`. It contains no tool or assistant
> references on purpose. The build prompts and review gates live outside the repo.

## 0. Summary (reusable paragraph)

klu is a one-command, laptop-sized model of a real multi-cluster Kubernetes platform. A single kind
"management" cluster runs Cluster API (Docker provider) and one Flux instance, which stamps out three
Kubernetes clusters (a shared-services cluster and two workload clusters) and then configures all of them
from OCI artifacts held in a local registry, so nothing depends on GitHub or the internet after the first
image pull. The clusters are joined with Cilium ClusterMesh for pod-to-pod connectivity and global
services, and peer over BGP with a router container that advertises service IPs the way a top-of-rack
switch would. A three-node HashiCorp Vault Raft cluster, auto-unsealed through a Transit engine and
bootstrapped without manual steps, acts as the PKI and secrets root for the whole fleet: cert-manager and
External Secrets in every cluster authenticate to it with per-cluster Kubernetes auth, and a
VictoriaMetrics/Grafana hub collects metrics and Hubble flow data from every cluster over Vault-issued TLS.
It is built in five gated phases, each independently verifiable, and exists for learning, as a portfolio
piece, and as a live demo for interviews.

---

## 1. Goals and non-goals

Goals
- G1 One-command up/down/verify on a single WSL2 box, rebuildable from a cold start in ≤ 20 min with a warm registry cache.
- G2 Everything declarative after bootstrap: cluster lifecycle (Cluster API), add-ons (Flux), cross-cluster ordering (`dependsOn`).
- G3 Real cross-cluster behaviours worth demoing: ClusterMesh pod-to-pod and global services, BGP sessions and LoadBalancer IP advertisement, Vault-backed PKI and secrets in every cluster, central metrics.
- G4 Deterministic: every version pinned, every script idempotent, every phase gated.
- G5 Failure-friendly: the fleet is a source of realistic faults (see §13, korb scenarios).

Non-goals
- Production hardening, HA control planes, multi-node etcd, upgrade testing of Cluster API itself.
- Surviving a host reboot in place (see §5.11: reboot = rebuild).
- IPv6 / dual-stack, Windows-native tooling, Docker Desktop.

---

## 2. Topology and address plan

Nine kind-node containers plus two infrastructure containers, all on one Docker bridge network named `kind`
(CAPD hard-codes that name in the pinned release, and kind adopts a pre-existing network of that name;
both verified, see §4.2).

| Cluster | Role | Nodes | Cilium name / id | Pod CIDR | Service CIDR | BGP ASN | LB pool (reserved IPs) |
|---|---|---|---|---|---|---|---|
| `klu-mgmt` (kind CLI, not CAPI) | CAPI, Flux, Transit unsealer | 1 CP | n/a (kindnet) | 10.244.0.0/16 | 10.96.0.0/16 | none | none (NodePort only) |
| `shared-services` | Vault HA, observability hub, mesh anchor | 1 CP + 3 workers | `shared-services` / 1 | 10.11.0.0/16 | 10.111.0.0/16 | 65001 | 10.251.1.0/24 |
| `workload-01` | demo workloads | 1 CP + 1 worker | `workload-01` / 2 | 10.12.0.0/16 | 10.112.0.0/16 | 65002 | 10.251.2.0/24 |
| `workload-02` | demo workloads | 1 CP + 1 worker | `workload-02` / 3 | 10.13.0.0/16 | 10.113.0.0/16 | 65003 | 10.251.3.0/24 |

Infrastructure containers (static IPs, outside Docker's dynamic range):

| Container | IP | Purpose |
|---|---|---|
| Docker network `kind` | subnet `10.250.0.0/16`, gateway `10.250.0.1`, `--ip-range 10.250.0.0/17` | Dynamic IPs for node and LB containers come only from the lower half. |
| `klu-zot` | `10.250.128.2:5000` (also published on `127.0.0.1:5000`) | OCI registry: pull-through cache and Flux artifact store |
| `klu-frr` (ASN 65000) | `10.250.128.3` | Top-of-rack router, BGP listen range `10.250.0.0/17` |

Reserved LoadBalancer IPs (assigned with the `lbipam.cilium.io/ips` annotation so every consumer config is static):

| IP | Service |
|---|---|
| 10.251.1.10 / 10.251.2.10 / 10.251.3.10 | `clustermesh-apiserver` in shared-services / workload-01 / workload-02 |
| 10.251.1.20 | Vault active endpoint (`vault-active` service, port 8200) |
| 10.251.1.100 / 10.251.2.100 / 10.251.3.100 | Phase 2 `echo` probe services (reachability tests) |
| 10.251.1.30 | VictoriaMetrics hub (8428, TLS) |
| 10.251.1.31 | Grafana (443/3000) |
| 10.250.200.0/24 | Fallback L2-announced LB pool (in-subnet, used only if §5.4 fallback is switched on) |

Rules enforced by a static test (`tests/static/address-plan`): no overlap between any two Pod, Service,
Docker, or LB ranges; unique cluster names, IDs, and ASNs; every LB reserved IP lies inside its cluster's pool;
`10.250.200.0/24` lies inside `10.250.0.0/16` and outside `10.250.0.0/17` and `10.250.128.0/24`.
`10.250.0.0/16` and `10.251.0.0/16` are defaults in `config/klu.env`; preflight refuses to start if either
collides with a host route (VPN safety).

Node counts. Workload clusters use 1 control plane + 1 worker. shared-services uses 1 CP + 3 workers: three
Vault Raft replicas need three schedulable nodes with hard pod anti-affinity, and the CP stays tainted.
(Alternative: 1 CP + 2 workers with the control-plane taint removed, saves ~0.7 GiB; rejected because it
makes a "kill one node" Vault demo also kill the API server.) Every cluster has exactly one control-plane
replica; HA control planes are out of scope.

---

## 3. Host: WSL2, resource budget, sysctls, preflight

### 3.1 Target host
64 GB Windows laptop, WSL2, **Docker Engine installed inside the WSL distro with systemd enabled**.
Docker Desktop is unsupported: its VM isolates container IPs from the WSL distro, which breaks §5.4
(host routes) and every `docker exec` / direct-IP assumption. Preflight detects Desktop and fails.

### 3.2 Memory budget (estimates, not measurements)
These are engineering estimates for planning. Phase gates require `make resources` (a `docker stats --no-stream`
snapshot) to be saved to `docs/measured/phase-N.txt` so the table can be replaced with real numbers.

| Item | Steady GiB | Notes |
|---|---|---|
| WSL base, Docker, containerd, page cache floor | 1.5 | |
| `klu-zot`, `klu-frr` | 0.6 | Zot's working set grows with cache; page cache is reclaimable |
| **klu-mgmt** | **3.0** | node 1.3, CAPI + CAPD + clusterctl cert-manager 0.65, Flux 0.6, Transit Vault 0.2, kindnet/coredns 0.15 |
| **shared-services** | **7.0** | CP 1.65 (apiserver, etcd, Cilium); 3 workers × 0.6; Vault 3 × 0.3; VictoriaMetrics 1.2 (limit 2.0); Grafana 0.25; cert-manager 0.15; ESO 0.2; vmagent 0.1; clustermesh-apiserver 0.2; Hubble relay 0.1; headroom 0.5 |
| **workload-01** | **3.5** | CP 1.65, worker 0.6, cert-manager 0.15, ESO 0.2, vmagent 0.1, clustermesh-apiserver 0.2, relay 0.1, demo pods 0.2, headroom 0.3 |
| **workload-02** | **3.5** | same |
| Infra + base subtotal | 2.1 | rows 1–2 |
| **Fleet steady-state total** | **~19 GiB** | 2.1 + 3.0 + 7.0 + 3.5 + 3.5 |
| Bring-up transient peak (+35%: image extraction, helm renders, kubeadm) | ~26 GiB | |
| Recommended `memory=` for WSL | **40 GB** (given) | ~14 GiB margin for the editor, korb dev loops, and burst. 28 GB is the floor. |

Control-plane nodes cost ~1.65 GiB each because kubeadm runs apiserver, etcd, scheduler, controller-manager
and the Cilium agent there. That is the reason workloads stay at 1 CP + 1 worker.

CPU: provision `processors = (logical cores − 2)`, minimum 8. Disk: ~60 GB free in the WSL VHD (kind node image ~1 GB,
Zot cache 10–15 GB, containerd stores per node).

### 3.3 `.wslconfig` (Windows side, `%UserProfile%\.wslconfig`)
Keys verified against the WSL configuration reference (learn.microsoft.com/windows/wsl/wsl-config, fetched 2026-12-10):
```
[wsl2]
memory=40GB
processors=<N-2, min 8>
swap=8GB
vmIdleTimeout=3600000     # Windows 11: ms; default 60000 would stop the VM while clusters idle (see note below on -1)
loadKernelModules=vxlan,ip_set,xt_set,ip_set_hash_ip   # illustrative: list only what preflight reports as =m and not yet loaded
[experimental]
autoMemoryReclaim=gradual # dropCache (the default) evicts the page cache Zot and containerd rely on
sparseVhd=true
```
`networkingMode` stays at the default `NAT`. After editing: `wsl --shutdown`, wait ~8 s, relaunch.
The reference documents only the default (60000 ms); whether `-1` means "never" is unconfirmed, so this spec
uses 1 h. Preflight (run from WSL, reading the Windows file via `/mnt/c`) warns if the value is below 10 min.
(Open item O-6.)

### 3.4 Sysctls (inside WSL, persisted in `/etc/sysctl.d/99-klu.conf`)
```
fs.inotify.max_user_instances = 2048    # kind docs recommend 512 for one cluster; nine nodes plus containerd/kubelet watchers need more
fs.inotify.max_user_watches   = 1048576 # kind docs recommend 524288
net.ipv4.ip_forward           = 1       # Docker sets it; preflight asserts it
```
`make host-sysctl` prints the commands and refuses to run without explicit `SUDO_OK=1`.

### 3.5 Preflight (`bootstrap/preflight.sh`, `make preflight`)
Read-only. Never installs anything. Exits non-zero with a precise message per failure. Checks:
1. Running inside WSL2 (`/proc/sys/kernel/osrelease` contains `microsoft`), systemd is PID 1.
2. Docker Engine reachable (`docker info`), not Docker Desktop (`docker info --format '{{.OperatingSystem}}'` ≠ `Docker Desktop`); records `docker version` in the run log.
3. cgroup v2 (`stat -fc %T /sys/fs/cgroup` = `cgroup2fs`).
4. Kernel ≥ 5.10 and the Cilium-required config options (from `/proc/config.gz` or `/boot/config-*`; list taken from Cilium 1.20 system requirements: `CONFIG_BPF, BPF_SYSCALL, BPF_JIT, NET_CLS_BPF, NET_CLS_ACT, NET_SCH_INGRESS, CGROUP_BPF, CRYPTO_SHA1, VXLAN, FIB_RULES, NETFILTER_XT_SET, IP_SET, IP_SET_HASH_IP, NETFILTER_XT_MATCH_COMMENT, NETFILTER_XT_TARGET_CT, NETFILTER_XT_MATCH_MARK/SOCKET, NETFILTER_XT_TARGET_TPROXY/MARK`; `DEBUG_INFO_BTF` is warn-only). `=m` options require `modprobe -n` to succeed. Unknown if the stock WSL kernel carries every option: this check is how we find out (open item O-5).
5. Sysctls ≥ §3.4 values.
6. Free memory ≥ 30 GiB reported to WSL, free disk ≥ 60 GB on Docker's data root.
7. Address-plan collision check: `10.250.0.0/16`, `10.251.0.0/16` and the Pod/Service ranges do not intersect `ip route`, `docker network ls` subnets, or `/etc/resolv.conf` resolvers.
8. Required binaries present at pinned versions (via `.bin/` or PATH): kubectl, kind, clusterctl, flux, helm, cilium (cli), kustomize, kubeconform, jq, yq, openssl, curl. Prints the pinned download URL and sha256 from `config/tools.lock` for anything missing; does not download.
9. Ports free on 127.0.0.1: 5000.
10. Fleet state (informational): whether `klu-zot`, `klu-frr`, network `kind`, clusters already exist, so `up.sh` can be re-run.

---

## 4. Versions (pinned) and what was verified

Pins live in `config/versions.env` (single source of truth). A static test asserts every manifest, script,
Makefile and `config/tools.lock` agrees with it. Verified 2026-12-10 from GitHub releases API, chart repo
indexes, and project docs.

### 4.1 Version table

| Component | Pin | Date | Evidence / why this one |
|---|---|---|---|
| Kubernetes (all clusters) | **v1.36.4** (`kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed`) | kind v0.33.0 notes | Cilium 1.20 compat page lists e2e-tested 1.33–1.36 only; Flux 2.10 needs ≥ 1.36.1 on 1.36; CAPI v1.14 management support tops at 1.36. K8s 1.37 is the kind default and is deliberately not used. |
| kind | **v0.33.0** | 2026-08-26 | latest release |
| Cluster API core/kubeadm/CAPD, clusterctl | **v1.14.5** | 2026-12-08 | Latest v1.14 patch. v1.15.0 shipped the same day (mgmt 1.34–1.37, adds `CAPD_DOCKER_NETWORK`, ClusterTopology beta default); not used until it ages. APIs are `v1beta2`, CAPD kinds are `DevCluster` / `DevMachineTemplate` (confirmed in v1.14.5 `clusterclass-quick-start.yaml`). |
| Flux (CLI + controllers) | **v2.10.2** | 2026-12-10 | Patch release; fixes OCI layer digest verification and bumps Helm to 4.3.3 (three GHSAs). `HelmRelease` `helm.toolkit.fluxcd.io/v2`, `Kustomization` `kustomize.toolkit.fluxcd.io/v1`, `OCIRepository` `source.toolkit.fluxcd.io/v1`. |
| Cilium (chart + images) | **1.20.5** | 2026-11-17 | latest stable. BGP CRDs are `cilium.io/v2` (v2alpha1 in 1.16–1.17, `v2` from 1.18; BGPv1 `CiliumBGPPeeringPolicy` removed in 1.20; verified by diffing the docs at tags v1.16.0–v1.20.5). `CiliumLoadBalancerIPPool` is `cilium.io/v2`; `CiliumL2AnnouncementPolicy` is `cilium.io/v2alpha1`. |
| Cilium CLI | **v0.20.3** | 2026-11-12 | for `cilium bgp peers`, `cilium clustermesh status` |
| FRRouting | **10.7.1** (`quay.io/frrouting/frr:10.7.1`, tag confirmed on quay) | 2026-08-31 | |
| Zot | **v2.1.24** (full image with sync extension, not `-minimal`) | 2026-12-06 | image repo path unverified (anonymous GHCR manifest request returned 401); build prompt must confirm and record the digest |
| HashiCorp Vault | **2.2.2** via chart **hashicorp/vault 0.35.0** (appVersion 2.2.2) | 2026-11-12 / 11-27 | chart appVersion verified in `Chart.yaml`; image `hashicorp/vault:2.2.2` tag exists on Docker Hub. `seal "transit"` stanza fields re-read from current docs. |
| Bank-Vaults `vault-operator` | v1.24.1 (**not used**) | 2026-09-30 | see §5.6 for why |
| cert-manager | **v1.21.3** | 2026-10-23 | latest stable minor; v1.22 is alpha/beta; clusterctl installs its own copy on the mgmt cluster and is left alone |
| external-secrets (chart = app) | **2.15.0** | 2026-11-10 | API `external-secrets.io/v1` |
| local-path-provisioner | **v0.0.38** | 2026-12-02 | CAPD/kubeadm clusters have **no default StorageClass** (the kind CLI adds one, CAPD does not); Vault Raft and VictoriaMetrics need PVCs |
| VictoriaMetrics single (chart) | **victoria-metrics-single 0.53.0** → app v1.158.0 | 2026-12-07 | |
| vmagent (chart) | **victoria-metrics-agent 0.54.0** → app v1.158.0 | 2026-12-07 | spokes (decision D4) |
| Grafana (chart) | **grafana-community/grafana 15.0.0** → app 13.4.0 | 2026-12-10 | **Trap:** the old `grafana.github.io/helm-charts` repo's `grafana` chart is frozen at 10.5.15 / app 12.3.1 (Jan 2026). Use `https://grafana-community.github.io/helm-charts`. |
| Prometheus (agent mode) | v3.16.0 (**not used**) | | the `prometheus` chart (31.1.0) has no first-class agent mode; see D4 |
| Docker Engine | latest observed 29.10.2; pin = whatever preflight records on first run | | compatibility with kind 0.33 not independently verified |
| Static toolchain (build machine) | helm v4.3.3, kustomize v5.8.3, kubeconform v0.8.0, shellcheck v0.12.0, yamllint v1.38.0, gitleaks v8.30.1, yq v4.54.3, bats-core v1.14.0 | | all latest releases as of the date above |

### 4.2 What was verified (and how)
- Cilium BGP Control Plane "does not program the datapath" (docs 1.20.5 landing page and `bgp-control-plane.rst`).
- Cilium v2 BGP resource shapes, `autoDiscovery`, `bgp listen range` guidance, graceful restart, service advertisement `LoadBalancerIP` (rst at tag v1.20.5).
- L2 announcements prerequisites and limits (docs 1.20.5): kube-proxy replacement required, devices must include the announcing interface, `k8sClientRateLimit` must be sized, incompatible with `externalTrafficPolicy: Local`, beta.
- ClusterMesh requirements and declarative Helm flow, including shared CA, `LoadBalancer` / `NodePort` / `ClusterIP` modes, cluster name ≤ 32 chars, id 1–255 (`setup.rst` at v1.20.5).
- Chart value paths: `tls.ca.cert`/`tls.ca.key` (base64 PEM), `clustermesh.apiserver.tls.auto.method`, `k8sServiceHost`, `k8sServiceHostRef`, `bgpControlPlane.*`, `l2announcements` (values.yaml at v1.20.5).
- FRR: `bgp listen range … peer-group`, `neighbor PEER remote-as external`, `bgp ebgp-requires-policy` semantics (FRR 10.7.1 docs).
- Flux `Kustomization.spec.kubeConfig.secretRef` (default key `value` or `value.yaml`; the Kustomization must be in the same namespace as the CAPI-created `<cluster>-kubeconfig` Secret).
- kind v0.33.0 `ensureNetwork`: an existing Docker network named `kind` is adopted, not recreated (`network.go`).
- CAPD v1.14 hard-codes the `kind` network (PR #14041 text: "CAPD currently hard-codes the `kind` Docker network").
- Zot on-demand sync as pull-through cache, containerd `hosts.toml` with `override_path = true` (Zot docs v2.1.24).
- Vault Transit seal parameters, token should be orphan + periodic (HashiCorp docs).
- WSL `.wslconfig` keys (Microsoft docs).

### 4.3 Not verified (nothing here could run Docker)
Everything below is a design claim that the live gates must prove. The build prompts carry it as "verify live".
- Cross-cluster reachability of BGP-advertised LB IPs (§5.4): derived from Linux routing semantics and Cilium docs, not executed.
- That the CAPD-generated `<cluster>-kubeconfig` server address (the `<cluster>-lb` container IP) is reachable from pods in `klu-mgmt`.
- That the stock WSL2 kernel carries all Cilium-required options (preflight finds out).
- That `kind` containers start deterministic IPs after Docker restarts (they do not; see §5.11).
- Zot image path/digest, `flux push artifact --insecure-registry` flag spelling, exact chart values for Vault's `extraSecretEnvironmentVars` and readiness probe defaults.
- `k8sServiceHost: auto` exists in the 1.20 chart values but is undocumented in the kube-proxy-free guide; not used.

---

## 5. Architecture decisions

### 5.1 One Flux, many clusters (ADR-1)
A single Flux instance on `klu-mgmt` reconciles every cluster. Two object patterns, both in namespace `fleet`
(the namespace holding the `Cluster` objects, because the kubeconfig Secret and the object that references it must share a namespace):
- **Pattern H (Helm into a child):** a `HelmRelease` created on the mgmt cluster with `spec.kubeConfig.secretRef.name: <cluster>-kubeconfig`. Flux's helm-controller installs the chart into the child and stores release state there.
- **Pattern K (raw manifests into a child):** a Flux `Kustomization` with `spec.kubeConfig.secretRef.name: <cluster>-kubeconfig` applies CRs (Cilium BGP/LB-IPAM resources, ClusterIssuers, …) into the child.
- Because every Flux object lives on the mgmt cluster, `dependsOn` works across clusters: `workload-01-cert-manager-config` can `dependsOn` `shared-services-vault`.
- The Cluster API objects (`ClusterClass`, `Cluster`) are themselves reconciled by Flux on the mgmt cluster (root Kustomization), so cluster lifecycle is GitOps too.
- CRD ordering rule: CRs are applied by a Kustomization that `dependsOn` the Kustomization that holds the HelmRelease installing the CRDs, and that Kustomization has `wait: true` (or `healthChecks` on the HelmRelease).
- Namespacing rule: `fleet` namespace; all object names are prefixed `<cluster>-…`.

### 5.2 Cilium delivery: Flux HelmRelease with `kubeConfig` (ADR-2)
Chosen over Cluster API Add-on Provider for Helm (CAAPH v0.6.6) and ClusterResourceSet.
- Reconciles in the same engine as everything else, so ordering is one `dependsOn` graph, and `kubectl get hr` is the single drift view.
- Per-cluster values come from ConfigMaps via `valuesFrom` (below), no templating language to learn.
- CAAPH keeps Cilium outside Flux's dependency graph (you would need CEL `healthCheckExprs` on a `HelmReleaseProxy` to wait for it), is pre-1.0, and stores per-cluster values in Go templates.
- ClusterResourceSet applies once with no drift correction and no Helm semantics.
- Cost accepted: Cilium cannot self-heal if its cluster's API endpoint is unreachable from the mgmt cluster. In a lab that is a feature (the failure is visible).
- Nodes become `Ready` once the Cilium DaemonSet is up. `HelmRelease` for Cilium uses `install.timeout: 10m`, `wait: true`, remediation retries unlimited.

**Pod and Service CIDRs are defined once, on the `Cluster` object** (`spec.clusterNetwork`), and Cilium runs `ipam.mode: kubernetes` so it consumes the node `podCIDR`s that kube-controller-manager allocates; a static test asserts the Cluster CIDRs equal the address plan and that no Cilium values file redefines them.

**Per-cluster values** are layered: `infrastructure/base/cilium/values.yaml` (shared) + `clusters/local/<c>/cilium-values.yaml` (cluster name, id, mesh peers) + a **vars ConfigMap** `klu-vars-<c>` in `fleet`, mapped by `valuesFrom` with `targetPath`:
`k8sServiceHost` ← `CP_HOST`, `k8sServicePort` ← `CP_PORT`.
`CP_HOST/CP_PORT` come from the CAPI `Cluster.spec.controlPlaneEndpoint` (for CAPD this is the IP of the `<cluster>-lb` container), written by `bootstrap/vars-sync.sh` as soon as the Cluster reports an endpoint. That script is idempotent and is the one runtime-generated input to the fleet; it is documented, not hidden.
Experiment for later (not required): resolve the `<cluster>-lb` container name instead of the IP. Pods are assumed unable to resolve Docker container names (the node resolver is not Docker's embedded DNS inside the pod network namespace; unverified), so the IP route is the default.

**kube-proxy**: the ClusterClass `KubeadmControlPlaneTemplate` sets `initConfiguration.skipPhases: [addon/kube-proxy]`; Cilium runs `kubeProxyReplacement: true`. Verified acceptance: no `kube-proxy` DaemonSet and no `KUBE-SERVICES` chain in a node's iptables.

### 5.3 Flux source: OCI artifacts in Zot (ADR-3)
- `make push` runs `flux push artifact oci://127.0.0.1:5000/klu/fleet:<git-short-sha-or-dirty-hash> --path=. (filtered) --source=… --revision=…` and re-tags `:dev`. The mgmt cluster pulls `oci://10.250.128.2:5000/klu/fleet` with `OCIRepository.spec.insecure: true`, `ref.tag: dev`, `interval: 1m`.
- Pushed content is exactly: `clusters/`, `infrastructure/`, `cluster-classes/`. Not `.secrets/`, not scripts, not docs. A static test asserts the artifact path list excludes them.
- Flux 2.10.2 verifies every layer digest of an OCI artifact after extraction (release note), so a truncated push fails loudly.
- The source repository can live on GitHub; GitHub is a place to keep history, not a runtime dependency. A later optional mode: replace `OCIRepository` with `GitRepository` (one file) for a "real GitOps" demo, or add a CI step that runs `make push` to a hosted registry.

### 5.4 BGP, LoadBalancer IPs and reachability (ADR-4; the core networking conclusion)

**Facts**
1. Cilium BGP Control Plane advertises routes; it does not program the datapath ("Because BGP Control Plane does not program the datapath, do not use it to establish reachability within the cluster", Cilium docs). A cluster that learns another cluster's Pod CIDR over BGP does not gain a route to it. That is why pod-to-pod across clusters uses **ClusterMesh** (§5.5), not BGP.
2. CAPD nodes have a default gateway of the Docker bridge (`10.250.0.1`), which lives in the WSL network namespace and knows nothing about BGP.
3. A LoadBalancer IP is a virtual IP; no node owns it as an interface address. Whoever sends to it must have a route (L3) or get an ARP reply (L2).

**Therefore: advertising an LB IP to FRR does not by itself make it reachable from another cluster's nodes.** FRR learns `10.251.1.20/32 via <node IPs>`, but the other cluster's nodes never ask FRR.

**Default (mode `bgp`)**: L3 via the router.
- LB pools live **outside** the bridge subnet (`10.251.0.0/16`). Inside the subnet, nodes would treat the pool as on-link and ARP for it; nobody answers, and a Linux router will not proxy-ARP out of the interface the request arrived on.
- Every node of every cluster carries one static route: `10.251.0.0/16 via 10.250.128.3` (FRR). Delivered by a tiny DaemonSet `klu-lb-routes` (hostNetwork, `NET_ADMIN`, `ip route replace`, re-asserted every 30 s so it survives node-container restarts; deployed by Flux right after Cilium). A ClusterClass `preKubeadmCommands` route was rejected: it does not persist across a container restart.
- FRR (`net.ipv4.ip_forward=1`, `NET_ADMIN` and `NET_RAW`, `send_redirects=0` on eth0) installs BGP-learned `/32`s into its kernel FIB via zebra and forwards to a node that advertises the service. `maximum-paths 8` gives ECMP over all advertising nodes.
- Return path is asymmetric but valid: the serving node replies straight to the client node on the shared L2 segment; the client node's reverse-path check passes because its route to the LB prefix and to the reply's source uses the same interface.
- The WSL host needs one route to reach LB IPs for demos: `make host-routes` (prints / applies `ip route replace 10.251.0.0/16 via 10.250.128.3`, sudo-gated).
- Pods that reach another cluster's LB IP leave through the node (masqueraded to the node IP; the pod CIDRs are not in the native-routing CIDR), which then follows the static route.

**Fallback (mode `l2`)**: Cilium L2 announcements.
- Switch with one variable (`LB_MODE=l2` in `config/klu.env`): LB pools become `10.250.200.0/24` (in-subnet, outside Docker's dynamic range), `CiliumL2AnnouncementPolicy` selects LoadBalancer services on `^eth0$`, `l2announcements.enabled=true` with a sized `k8sClientRateLimit`, and `klu-lb-routes` is not deployed.
- All nodes of all clusters share the bridge L2 segment, so a leader node per service answers ARP and every client (nodes, the WSL host) reaches it with no routes at all.
- Costs from the docs: beta; needs the announcing device in `devices`; a lease per service increases API load; incompatible with `externalTrafficPolicy: Local`; one node takes all traffic for a VIP (no balancing before the cluster).
- BGP stays enabled in this mode for sessions, advertised routes and the FRR demo; it just stops being the path that carries traffic.

**Conclusion**
- Keep BGP, peer every cluster with one FRR container, advertise LB IPs and Pod CIDRs. Make LB IPs reachable with **static node routes via FRR** (default). Keep **L2 announcements** as a switchable fallback. State this honestly in the README: BGP here demonstrates route exchange and failover; traffic reachability is made real by the node routes.
- The Phase 2 live gate proves reachability explicitly (from a node container of cluster A, from a pod in cluster A, and from the WSL host) before anything depends on it. If the default fails after two fixes, flip `LB_MODE=l2` and record why in `docs/decisions/`.
- Not executed here: no Docker available to the author of this spec. Treat the default as a well-grounded hypothesis.

**FRR configuration contract** (`config/frr/frr.conf`, `config/frr/daemons`, run with `--network kind --ip 10.250.128.3`, `--cap-add NET_ADMIN --cap-add NET_RAW`, `--sysctl net.ipv4.ip_forward=1`): `bgpd=yes`, `zebra=yes`; `router bgp 65000`; `bgp router-id 10.250.128.3`; peer-group `CILIUM` with `remote-as external` (clusters have different ASNs); `bgp listen range 10.250.0.0/17 peer-group CILIUM` (CAPD node IPs are dynamic, FRR accepts any node); `no bgp ebgp-requires-policy` (otherwise FRR 10.x drops all eBGP routes without policy); IPv4 unicast activated for the peer-group; `maximum-paths 8`. Cilium initiates every session (the Cilium speaker does not listen unless `localPort` is set), FRR stays passive on the range. Verify with `docker exec klu-frr vtysh -c 'show bgp summary'`, `show bgp ipv4 unicast`, `show ip route bgp`.

**Cilium side** (per cluster): `CiliumBGPClusterConfig` (instance `klu`, `localASN` per table, one peer `10.250.128.3` / `peerASN: 65000`), one shared `CiliumBGPPeerConfig` (families ipv4 unicast, graceful restart on, 3 s keepalive / 9 s hold for visible failure demos), `CiliumBGPAdvertisement` objects for `PodCIDR` and `Service` (`LoadBalancerIP`), `CiliumLoadBalancerIPPool` per cluster. All `apiVersion: cilium.io/v2` (valid from 1.18; pinned 1.20.5). `bgpControlPlane.enabled=true`.
`cilium bgp peers` shows `established` for every node; FRR shows N established neighbors per cluster.

### 5.5 ClusterMesh (ADR-5)
- Datapath: VXLAN tunnel mode, identical on all clusters (ClusterMesh requires one mode). Nodes reach each other over the shared bridge, which is the only inter-cluster IP requirement. Pod CIDRs do not need to be routable, so BGP stays out of the pod data path.
- Unique `cluster.name` / `cluster.id` per §2, non-overlapping Pod CIDRs, same `maxConnectedClusters` (default).
- `clustermesh.useAPIServer=true`; API server exposed as a `LoadBalancer` service with the reserved IPs (§2). Peers are declared in values (`clustermesh.config.clusters[]` with `ips` or `address`, port 2379), the declarative flow from the Cilium docs, not `cilium clustermesh connect`.
- Dependency: the mesh control plane rides on LB reachability (§5.4). That is intentional: a BGP or route failure partitions the mesh, which is a korb scenario. If Phase 2's reachability proof fails and L2 mode is also unusable, fall back to `service.type: NodePort` (needs stable node IPs; acceptable in this rebuild-on-reboot lab).
- **TLS decision**: ClusterMesh certs are **Cilium-generated** (`tls.auto.method: helm`) from a **fleet-wide Cilium CA** that `up.sh` generates once with openssl into `.secrets/cilium-ca/`. It reaches each cluster's HelmRelease through a mgmt-cluster Secret `klu-cilium-ca` and `valuesFrom` into `tls.ca.cert` / `tls.ca.key` (the chart wants base64-encoded PEM, so the Secret stores the base64 text and Flux decodes one layer). There is no copy-the-secret step and no race, and no key ever enters git.
- Vault-issued ClusterMesh certs (`tls.auto.method: certmanager`) are an optional later step. They create a cycle (mesh → cert-manager → Vault → LB → BGP/routes → mesh). The cycle is tolerable but not for first boot, so it is excluded from phases 1–5 and appears in §13.
- Hubble certs are different: Phase 5 moves Hubble to `hubble.tls.auto.method: certmanager` with the Vault `ClusterIssuer`, because Hubble depends on nothing the Vault path depends on.
- Demonstration criteria: pod in workload-01 reaches a pod IP in workload-02 and in shared-services directly; a `service.cilium.io/global: "true"` Service resolves to backends in two clusters; `service.cilium.io/affinity` flips preference; a cross-cluster `CiliumNetworkPolicy` using `io.cilium.k8s.policy.cluster` denies/permits as written. `socketLB.hostNamespaceOnly` is *not* set by default; evaluate during Phase 2 only if global service access from pods misbehaves.

### 5.6 Vault: Transit unsealer on mgmt, HA cluster on shared-services (ADR-6)
**Transit unsealer**
- Official chart, `server.standalone`, file storage on a **1 Gi PVC** from the mgmt kind cluster's `standard` StorageClass; namespace `vault-transit`. The key survives pod/node-container restarts as long as the node container's filesystem does. It does not survive `down.sh`.
- Shamir with one share. Init and unseal are done by `bootstrap/transit-vault.sh` (idempotent; also `make unseal-transit` after any restart). Unseal key and root token live only in `.secrets/transit/` (mode 0600).
- Listener TLS with a **lab CA** (`.secrets/lab-ca/`, openssl, 10-year root, leaf SANs: mgmt node IP, `127.0.0.1`, `vault-transit.vault-transit.svc`). Exposed through NodePort `30200`; address `https://<mgmt-node-ip>:30200`. The mgmt node IP is captured by `vars-sync.sh` into `klu-vars` as `TRANSIT_ADDR`.
- One Transit key `klu-autounseal` and a policy allowing only `transit/encrypt/klu-autounseal` and `transit/decrypt/klu-autounseal`. The token handed to the HA cluster is **orphan and periodic** (HashiCorp's guidance), stored as Secret `vault-transit-token` in the shared-services `vault` namespace and mounted as `VAULT_TOKEN`.
- State this plainly in the README: if `klu-mgmt` is deleted, every HA Vault is unrecoverable (the seal key is gone); that is the intended blast-radius lesson. A reboot of the whole host is also "rebuild" (§5.11).

**HA Vault (shared-services)**
- Official `hashicorp/vault` chart 0.35.0, HA + integrated Raft, 3 replicas, required pod anti-affinity on hostname, PVC 2 Gi each (`local-path` via the pinned provisioner), `seal "transit"` pointing at `TRANSIT_ADDR` (Flux `postBuild.substituteFrom` the `klu-vars` ConfigMap; `$${…}` escaping rules enforced by a static test), `retry_join` for all three peers with `leader_ca_cert_file`, listener TLS from Secret `vault-tls`, `telemetry { unauthenticated_metrics_access = true; prometheus_retention_time = "24h" }` for scraping.
- Service `vault-active` (type `LoadBalancer`, annotation `lbipam.cilium.io/ips: 10.251.1.20`, selector `vault-active=true`) is the one endpoint every other cluster uses.
- Listener certs: the `vault-tls` Secret is signed by the lab CA with SANs `10.251.1.20`, `127.0.0.1`, `vault.klu.local`, `vault.vault.svc`, `*.vault-internal`, `*.vault-internal.vault.svc.cluster.local`. It is seeded by `bootstrap/seed.sh` before pods need it (pods wait in `ContainerCreating` for a missing Secret volume, so ordering is tolerant, and the HelmRelease uses `wait: false` plus a Kustomization health check on the StatefulSet). Moving Vault's own listener cert onto Vault-issued certs is §13 (cycle).
- **Chosen bootstrap method: host-side idempotent script, not the Bank-Vaults operator.** `bootstrap/vault-bootstrap.sh` (run by `up.sh` and `make vault`):
  1. Wait for `vault-0` to answer `vault status` (sealed/uninit is fine).
  2. If uninitialised: `vault operator init -recovery-shares=1 -recovery-threshold=1 -format=json` and write the JSON to `.secrets/vault/init.json` (0600). Auto-unseal then unseals `vault-0`; `vault-1` and `vault-2` join through `retry_join` and unseal themselves.
  3. Wait for active leader and three Raft voters.
  4. With the root token: audit device (`file` to stdout), KV v2 at `secret/`, PKI: `pki` root CA (10 y, CN `klu root`), `pki_int` intermediate CSR signed by the root (5 y), role `klu-workloads` (`klu.local`, `svc.cluster.local`, subdomains and IP SANs allowed, max TTL 72 h), role `klu-hubble` (SANs `*.hubble-grpc.cilium.io` etc.; exact set derived from the Cilium chart's cert-manager templates), issuing and CRL URLs set, policies `pki-issue`, `eso-read`.
  5. Export `klu-root-ca.crt` and `klu-chain.crt` to `.secrets/pki/`; seed ConfigMap `klu-vault-ca` into each cluster.
  Every step reads before it writes (re-runnable, converges, never re-inits).
- Why not Bank-Vaults: it is maintained (v1.24.1, Sept 2026), but it adds an operator and a CR whose field names are easy to get wrong without a cluster to test on; its unsealing and secret-storage model overlaps with Transit auto-unseal; Vault 2.x support is unconfirmed; and its declarative `externalConfig` cannot express per-cluster Kubernetes auth whose CA and token are only known at runtime. Revisit if config drift becomes the interesting problem (D3).
- Alternative worth a future write-up: Vault config via the Terraform `vault` provider run by a Job.

### 5.7 Per-cluster Kubernetes auth in Vault (ADR-7)
Who: **`bootstrap/vault-onboard.sh <cluster>`**, run on the host by `up.sh` for each cluster after that cluster is Ready, and by `make vault-onboard CLUSTER=…`. Owner of the Vault side; Flux owns the cluster side.

Order (per cluster `C`, all idempotent):
1. Flux `Kustomization` `C-vault-reviewer` (pattern K) creates in `C`: namespace `klu-system`, ServiceAccount `vault-tokenreviewer`, `ClusterRoleBinding` to `system:auth-delegator`, and a `kubernetes.io/service-account-token` Secret for that SA (long-lived, explicit).
2. Script reads from `C` (via its CAPI kubeconfig): the CA from that Secret's `ca.crt`, the reviewer JWT from `token`, and the API address from `Cluster.spec.controlPlaneEndpoint` (`https://<C-lb-ip>:6443`, reachable from the shared-services nodes because they share the bridge).
3. Using the root token from `.secrets/vault/init.json`: `vault auth enable -path=k8s-C kubernetes` if absent; `vault write auth/k8s-C/config kubernetes_host=… kubernetes_ca_cert=… token_reviewer_jwt=…` (rewritten every run, so a rebuilt cluster converges); roles `cert-manager` (SA `cert-manager`/ns `cert-manager`, policy `pki-issue`, TTL 15 m) and `eso` (SA `external-secrets`/ns `external-secrets`, policy `eso-read`, TTL 15 m). For shared-services itself the same mount is created, no special case.
4. Writes a sentinel ConfigMap `vault-onboarded-C` in `fleet` on the mgmt cluster (timestamp, mount path). `verify.sh` asserts it.
Trade-offs documented in README: long-lived reviewer token vs. "client JWT as reviewer" (omit `token_reviewer_jwt`, bind `system:auth-delegator` to each client SA: no long-lived secret, but more RBAC per consumer). Default is the former for debuggability.
Soft ordering with Phase 4 resources: `ClusterIssuer` and `ClusterSecretStore` are retry-tolerant and not Ready until the mount exists. `up.sh` runs onboarding before Phase 4's Kustomizations are first reconciled, so a clean run shows no red.

### 5.8 cert-manager and External Secrets (Phase 4)
- Both installed by Flux on shared-services, workload-01, workload-02 (not on mgmt).
- `ClusterIssuer klu-vault`: Vault issuer at `https://10.251.1.20:8200`, path `pki_int/sign/klu-workloads`, CA from `klu-vault-ca`, Kubernetes auth with `mountPath: /v1/auth/k8s-<cluster>`, role `cert-manager`, `serviceAccountRef: cert-manager` (needs the RBAC that lets cert-manager mint a token for that SA).
- `ClusterSecretStore vault`: provider Vault, `path: secret`, version v2, `auth.kubernetes.mountPath: k8s-<cluster>`, role `eso`, `serviceAccountRef` external-secrets, `caProvider` ConfigMap `klu-vault-ca`.
- Demo objects per cluster: `Certificate klu-demo` (issued by Vault; asserted Ready, issuer CN checked) and `ExternalSecret klu-demo` reading `secret/klu/demo` (value seeded by the bootstrap script). Both appear in `verify.sh`.
- The mgmt cluster's cert-manager (installed by clusterctl for CAPI webhooks) is deliberately not touched or managed by Flux.

### 5.9 Observability (Phase 5)
- **Hub (shared-services)**: VictoriaMetrics single-node (chart 0.53.0, retention 7 d, 10 Gi PVC), Grafana (community chart 15.0.0) with the VM datasource provisioned. VM serves TLS with a cert-manager `Certificate` from `klu-vault` (SAN `10.251.1.30`, `vm.klu.local`) and requires basic auth (`-httpAuth.*`) with the password from Vault via ExternalSecret. Services are LoadBalancers on the reserved IPs. Vault is scraped on `/v1/sys/metrics?format=prometheus`.
- **Spokes (every cluster incl. shared-services)**: `vmagent` (chart 0.54.0) scraping Cilium agent (9962), operator (9963), Hubble (9965), clustermesh-apiserver, cert-manager (9402), ESO, kubelet/cadvisor; `external_labels: {cluster: <name>}`; `remote_write` to `https://10.251.1.30:8428/api/v1/write` with TLS CA and basic auth from ExternalSecret.
- **Hubble**: relay enabled in every cluster; Hubble server/relay/client certs from `klu-vault` (`hubble.tls.auto.method: certmanager`, `certManagerIssuerRef` → `ClusterIssuer klu-vault`, `klu-hubble` PKI role). Hubble metrics were already enabled in Phase 1, relay and UI-less mTLS arrive here.
- Dashboards are vendored from upstream sources (Cilium/Hubble, Vault, Flux, cert-manager) with a `PROVENANCE.md` listing each source URL and sha256. No hand-authored fake dashboards.
- Decision D4: vmagent instead of Prometheus Agent: same release train as the hub, one pin, a maintained chart; Prometheus's agent mode is a flag (`--agent`) the community chart does not model first-class. A swap is a one-directory change if wanted for the CV.

### 5.10 Secrets handling (ADR-8)
- `.secrets/` (gitignored, `chmod 700`, files `600`): `lab-ca/`, `cilium-ca/`, `transit/`, `vault/init.json`, `pki/`, `kubeconfigs/`, plus `.env.local`. Nothing under `.secrets/` is ever pushed to Zot or committed.
- `.gitleaks.toml` with an allowlist limited to documented test fixtures; `make secrets-scan` runs gitleaks on the working tree **and** `git log -p` and is part of `make static`. A static test greps scripts for `echo`/`printf` of token variables and for `set -x` around secret handling.
- Scripts never print tokens; they log paths. `trap` removes temp files. Root token is only ever read by `vault-bootstrap.sh`, `vault-onboard.sh`, and `verify.sh`.
- No third-party credentials are required anywhere. Registry pull-through uses anonymous upstream access.

### 5.11 Lifecycle and reboot semantics (ADR-9)
- CAPD node and LB containers get dynamic Docker IPs. Docker re-allocates on every container start, so after a host/WSL restart node IPs, control-plane endpoints, and `TRANSIT_ADDR` can all change, and Cluster API will not repair that. Therefore: **a full host reboot means rebuild**. `up.sh` is fast on a warm Zot cache (target ≤ 20 min).
- Fast paths: `make down-clusters` removes only the three CAPI clusters (mgmt, Zot, FRR and the persistent Transit unsealer survive); `make up` then re-creates them; shared-services gets a fresh Vault (new init, new `.secrets/vault/`), while the Transit key persists. `make recover` only unseals the Transit Vault and re-runs `vars-sync`/`doctor` if the mgmt container alone was restarted; it never tries to heal CAPD clusters.
- `make down` removes everything it created, in reverse order, and never touches containers or networks it did not label (`io.klu.managed=true`). `.secrets/` is deleted only by `make purge-secrets` after a typed confirmation.

---

## 6. Repository layout

```
klu/
├── Makefile
├── README.md                     # includes the plain-language summary, honest BGP note, reboot semantics
├── config/
│   ├── klu.env                   # address plan, LB_MODE, names
│   ├── versions.env              # single source of version truth
│   ├── tools.lock                # url + sha256 per tool
│   ├── kind/mgmt.yaml            # docker.sock mount, node image digest, extraPortMappings none
│   ├── zot/config.json           # storage, sync (on-demand mirrors), http.compat docker2s2
│   ├── containerd/hosts/         # templates for docker.io ghcr.io quay.io registry.k8s.io
│   └── frr/{frr.conf,daemons}
├── bootstrap/
│   ├── lib/common.sh             # logging, retry, wait helpers, label discipline (set -euo pipefail)
│   ├── preflight.sh  up.sh  down.sh  verify.sh
│   ├── network.sh registry.sh frr.sh mgmt.sh capi.sh flux.sh push.sh
│   ├── seed.sh vars-sync.sh transit-vault.sh vault-bootstrap.sh vault-onboard.sh host-routes.sh
├── cluster-classes/docker-base/  # ClusterClass + templates (v1beta2, Dev* kinds)
├── infrastructure/base/
│   ├── cilium/                   # HelmRepository/OCI source, HelmRelease, shared values
│   ├── cilium-config/            # BGP, LB-IPAM, (L2), ClusterMesh peers, klu-lb-routes DaemonSet
│   ├── local-path-provisioner/   # vendored pinned manifest + provenance
│   ├── vault-reviewer/           # SA + auth-delegator + token Secret
│   ├── vault-ha/                 # HelmRelease + config
│   ├── cert-manager/  cert-manager-config/
│   ├── external-secrets/  external-secrets-config/
│   ├── observability-hub/  observability-spoke/  hubble/
├── clusters/local/
│   ├── mgmt/                     # root Kustomizations, OCIRepository, ClusterClass, namespaces
│   ├── shared-services/  workload-01/  workload-02/   # Cluster object + per-cluster values and Kustomizations
├── tests/
│   ├── static/                   # address-plan, dag-acyclic, versions-agree, render+kubeconform, artifact-paths, no-secrets
│   ├── bats/                     # script tests with a PATH-shimmed docker/kubectl
│   └── fixtures/vars.env
├── docs/{SPEC.md,decisions/,measured/,runbook.md}
├── .secrets/                     # gitignored
├── .gitignore  .gitleaks.toml  .yamllint.yaml  .shellcheckrc  .editorconfig
```

---

## 7. Flux dependency graph

All objects in namespace `fleet` on `klu-mgmt` unless noted. `→` = `dependsOn`. `C` ∈ {shared-services, workload-01, workload-02}.

```
klu-root (OCIRepository klu, Kustomization)         # ClusterClass, Cluster objects, per-cluster Kustomizations
 └─ C-cluster-ready                                  # gate: Cluster Ready=ControlPlaneInitialized (health check on Cluster)
     └─ C-cilium            (HelmRelease, kubeConfig) wait: true      # nodes Ready
         ├─ C-cilium-config  (Kustomization, kubeConfig)              # LB pool, BGP, routes DS (mesh peers live in the Cilium values)
         │   └─ C-mesh-ready  (Kustomization with healthChecks: Deployment clustermesh-apiserver Available)
         ├─ C-local-path     (Kustomization, kubeConfig)              # storage
         └─ C-vault-reviewer (Kustomization, kubeConfig)              # SA/RBAC for token review
shared-services-local-path → shared-services-vault   (HelmRelease)    # also needs: seed (host), transit up (mgmt)
shared-services-vault → [host: vault-bootstrap.sh, vault-onboard.sh]   # not a Flux object
C-cert-manager      → C-cilium (+ C-local-path not needed)
C-cert-manager-config (ClusterIssuer)        → C-cert-manager, shared-services-vault   # soft-gated by host onboarding
C-external-secrets, C-external-secrets-config (ClusterSecretStore) → same pattern
shared-services-observability-hub → shared-services-{vault, cert-manager-config, external-secrets-config, local-path}
C-hubble (Cilium values overlay: certmanager method) → C-cert-manager-config
C-observability-spoke → C-external-secrets-config, shared-services-observability-hub
```
Enforced rules (tests):
- No cycles (static test builds the graph from rendered Kustomizations and HelmReleases, fails on any cycle).
- Cilium and BGP depend on nothing but the cluster being up. Vault TLS, Vault, and anything issued by Vault depend on Cilium; never the reverse.
- Anything whose name contains `config` and applies CRs has a `dependsOn` on the release that installs its CRDs.
- Each Kustomization sets `interval`, `timeout`, `retryInterval`, `prune: true`, `wait: true` or explicit `healthChecks`.

The deadlock this prevents: Cilium needs nothing from Vault; Vault's listener cert comes from the lab CA, not cert-manager; cert-manager needs Vault, but Vault does not need cert-manager; Hubble moves to Vault-issued certs only after everything it needs exists.

---

## 8. Phases and acceptance criteria

Each phase is its own build prompt (PROMPTS.md) and review gate (CHECKLIST.md). The build machine can only validate statically; the author runs each phase live on WSL.
Interpretation note: the original draft says Phase 2 adds "the second workload cluster". Here Phase 1 creates `workload-01`; Phase 2 adds `shared-services` (the second cluster, needed to test cross-cluster reachability) and then `workload-02` once the pair works (the third, proving the ClusterClass is reused unchanged and that the mesh is 3-way).

### Phase 1: registry, management cluster, CAPI, one workload cluster with Cilium
Build: preflight, tools lock, network, Zot (+ containerd mirror hosts), kind mgmt cluster (`docker.sock` mounted), clusterctl init (core, kubeadm bootstrap, kubeadm control plane, docker infra), Flux install, `OCIRepository` + root Kustomization, `ClusterClass docker-base`, Cluster `workload-01`, Cilium HelmRelease with per-cluster values and `vars-sync`, Hubble enabled with metrics (no relay), `verify.sh phase1`, Makefile skeleton, static test harness, `.gitignore`/gitleaks.
Done when (static): all static gates green; ClusterClass renders with `skipPhases: [addon/kube-proxy]`, no CNI, containerd `hosts.toml` mirrors pointing at `10.250.128.2:5000`, `eviction-hard` disabled like upstream's quick-start; Cilium values contain `kubeProxyReplacement: true`, distinct `k8sServiceHost` source, `cluster.name/id`; no secrets in tree.
Done when (live): `make phase1` converges on a fresh WSL; `workload-01` nodes Ready; `cilium status` OK; pod can resolve DNS and reach the internet through the cache; Zot catalog lists mirrored repos; second `make phase1` run is a no-op; `make down` leaves no `io.klu.managed` resources.

### Phase 2: FRR + BGP, then ClusterMesh + the remaining clusters
Build: FRR container, BGP resources, LB pools, `klu-lb-routes`, `host-routes`, L2 fallback switch, a reachability test pod set; `shared-services` cluster; Cilium CA seeding; ClusterMesh declarative config for all three clusters; `workload-02`; demo workloads for pod-to-pod, global service, cross-cluster policy; `verify.sh phase2`.
Done when (live): FRR `show bgp summary` shows every node of every cluster Established; `cilium bgp peers` agrees; each cluster's reserved LB IPs are visible in FRR's RIB; **LB IPs are reachable from a node container of another cluster, from a pod of another cluster, and from the WSL host**; `cilium clustermesh status --wait` OK on all three; pod-to-pod (by pod IP) works across all 6 ordered pairs; global service balances across two clusters; killing the FRR container shows sessions drop and graceful restart keeps routes for the configured time; restarting it converges without manual steps.

### Phase 3: Transit Vault, then HA Vault with PKI and per-cluster auth
Build: local-path provisioner, lab CA, Transit Vault on mgmt with PVC, `seed.sh`, Vault HA HelmRelease, `vault-bootstrap.sh`, `vault-onboard.sh`, reviewer Kustomization, `verify.sh phase3`, bats tests.
Done when (live): three Vault pods Ready, `vault operator raft list-peers` shows 3 voters, `vault status` unsealed via transit on all three; killing one pod re-unseals unaided; PKI issues a cert from `klu-workloads` with chain to `klu root`; `auth/k8s-<cluster>` exists for all three clusters and a test ServiceAccount token from each cluster logs in; deleting the Transit pod then restarting it (same PVC) and running `make unseal-transit` restores service.

### Phase 4: cert-manager and External Secrets on all clusters
Build: HelmReleases, `ClusterIssuer`, `ClusterSecretStore`, demo `Certificate` + `ExternalSecret`, extended verify.
Done when (live): in each cluster `Certificate klu-demo` is Ready with an issuer chain that validates against `klu-root-ca.crt`; `ExternalSecret klu-demo` is Synced and the Secret value equals the Vault value; rotating the Vault value is picked up within the refresh interval; a deliberately mis-bound role makes the store go not-Ready (negative test kept in `verify.sh --negative`).

### Phase 5: observability hub and spokes plus Hubble relay
Build: VM hub, Grafana, vmagent spokes, TLS+basic auth, Hubble relay on Vault certs, dashboards with provenance, Vault scrape.
Done when (live): every cluster appears as a `cluster` label value in VM; Cilium, Hubble, cert-manager, ESO, and Vault series present; `hubble observe` via relay with mTLS works from each cluster; Grafana reachable at the reserved LB IP from WSL; cert renewal is exercised by issuing with a short TTL and watching VM scrapes survive it.

---

## 9. Scripts and Makefile contract

Every script: `#!/usr/bin/env bash`, `set -euo pipefail`, `IFS=$'\n\t'`, sourced `lib/common.sh`, `--help`, shellcheck-clean at `-S style` with no blanket disables, idempotent (check state, converge, report "unchanged" vs "changed"), safe to Ctrl-C and re-run, and tagged resources with `io.klu.managed=true`. Retries use bounded loops with explicit timeouts and a final failing message that names the thing waited for. No `sleep` as synchronisation without a condition. No `|| true` except where a comment explains the exact expected failure.

Makefile targets (every target `.PHONY`, documented by `make help`):
`preflight`, `tools-static` (user-space static toolchain to `.bin/`), `tools-runtime` (kind, kubectl, clusterctl, cilium; Ian's WSL only), `host-sysctl`, `host-routes`, `network`, `registry`, `frr`, `mgmt`, `capi`, `flux`, `push`, `vars-sync`, `seed`, `unseal-transit`, `vault`, `vault-onboard CLUSTER=…`, `phase1` … `phase5` (cumulative and idempotent), `up` (= phase1…phase5), `down-clusters`, `down`, `recover`, `verify`, `verify-phase1` … `verify-phase5`, `static` (all static gates), `lint` (yamllint + shellcheck), `render` (kustomize/helm render), `schemas` (CRD→JSON schema), `test` (bats), `secrets-scan`, `doctor`, `resources`, `purge-secrets`.

`verify.sh` subcommands per phase; exit non-zero on any failure; prints one line per check (`ok:`/`FAIL:`) with the command that was run; supports `--json` and `--negative`. Full-run checks: CAPI machines Running, Flux objects Ready on mgmt (all of them, not only some), `cilium bgp peers` established on every node, FRR neighbor counts, mesh status, three Raft voters unsealed, Vault-issued certs Ready, cross-cluster pod-to-pod and global-service probes, LB reachability probes, metrics present for every `cluster` label.

---

## 10. Static validation contract (build machine has no Docker)

Allowed tools (user-space, pinned, checksum-verified, in `.bin/`): kustomize, flux CLI (for `flux build` where it works offline), helm (`helm template`, `helm lint`), kubeconform, yamllint, shellcheck, gitleaks, yq, jq, bats, openssl. Not allowed anywhere on that machine: Docker, Podman, kind, k3d, minikube, containerd, `sudo`.

Mandatory gates (`make static` must run all and fail on any):
1. `yamllint` on all YAML, config in repo, no `disable` rules except documented.
2. `shellcheck` on all scripts.
3. `kustomize build` for every directory that has a `kustomization.yaml`.
4. `helm template` for each HelmRelease with the exact pinned chart version and the exact merged values, output piped through kubeconform.
5. `kubeconform -strict` with **CRD schemas** (Cluster API v1beta2, Flux, Cilium, cert-manager, ESO, VM) generated from the pinned CRD sources by `make schemas` (sha256-verified inputs). `-ignore-missing-schemas` and `-skip` lists are forbidden except for `*.cilium.io` kinds that the chart's CRDs do not ship, each with a comment and a test that fails if the exemption becomes unnecessary.
6. Flux: `flux build kustomization … --dry-run` where it works offline; where `postBuild.substituteFrom` blocks that, `tests/static/render.sh` renders with `tests/fixtures/vars.env` and asserts no `${` remains. A custom test builds the dependency graph and asserts acyclic and that every `dependsOn` target exists.
7. Address-plan invariants (§2), version agreement (`versions.env` ↔ manifests ↔ `tools.lock` ↔ docs), artifact path filter (§5.3), no secret-looking content.
8. bats tests for scripts with a PATH-shimmed `docker`, `kubectl`, `kind`, `flux`, `clusterctl`, `vault` that record argv: assertions on the commands issued, on idempotence (second run issues no mutating command), and on failure paths (shim exits non-zero → script exits non-zero with the named message).
9. gitleaks on the tree and history.
Every check asserts something specific; a test that cannot fail is a defect.

---

## 11. Security notes
- Lab only: Vault with 1 recovery share and a root token on disk, a long-lived token-reviewer secret, `--insecure` plain HTTP to Zot, BGP without MD5, privileged FRR and route-writing DaemonSet. README lists each as a conscious simplification.
- Registry and FRR bind only to the `kind` network and `127.0.0.1`.
- Pod Security: workload namespaces default `baseline`; the route DaemonSet and Cilium run in `kube-system` (privileged). The `klu-lb-routes` DaemonSet drops every capability except `NET_ADMIN`, has a read-only root FS, and a fixed image digest.
- Supply chain: every image and chart pinned; images by digest where the project publishes one; `config/images.lock` generated by `make render` lists every image in the rendered fleet.

---

## 12. Known risks
| Risk | Mitigation |
|---|---|
| WSL kernel lacks a Cilium option | preflight finds it first; documented custom-kernel path (`kernel=` in `.wslconfig`) |
| LB route design fails live | L2 fallback behind one variable, proof step in Phase 2 |
| CAPD `<cluster>-lb` IP not reachable from mgmt pods | verify in Phase 1 gate before Cilium; fallback: kubeconfig rewrite through `docker inspect` in `vars-sync.sh` |
| Docker Hub rate limits during first fill | Zot on-demand sync; one warm-up `make warm-cache` that pre-pulls pinned images |
| inotify exhaustion | sysctls + preflight |
| Cilium agent and BGP behaviours on a nested kernel | each is a gate; failures are recorded in `docs/decisions/` |
| Reboot loses clusters | by design (§5.11) |

---

## 13. Future: korb scenarios
korb is a read-only Kubernetes diagnostics CLI. This fleet produces ready-made, reproducible faults for new rules and probes, each triggerable with one command (`make break-<name>` / `make fix-<name>`, to be added later, not part of phases 1–5):
1. **FRR BGP session down.** `docker stop klu-frr`: sessions drop; a probe correlates `cilium bgp peers` not-established with LB IPs unreachable from other clusters and with a stale or missing FRR route.
2. **Sealed or lost-quorum Vault node.** `kubectl delete pod vault-1` repeated, or revoke the Transit token: `vault status` sealed, Raft with < 2 voters, `ClusterIssuer` and `ClusterSecretStore` Not Ready with downstream symptoms.
3. **Expired or unrenewed Vault certificate.** Issue with a 2-minute TTL and stop cert-manager; `Certificate` `Ready=False`, Secret `notAfter` in the past, consumers (VM remote-write) failing TLS.
4. **ClusterMesh partition.** Drop the mesh LB route (`ip route del` via the DaemonSet) or stop FRR: `cilium clustermesh status` degraded, global service losing remote backends, cross-cluster policy implications.
5. **Flux remote kubeconfig Secret rotated.** Replace `<cluster>-kubeconfig` with a stale one: every Kustomization/HelmRelease with `kubeConfig` goes Not Ready with auth errors while the cluster itself is healthy.
Also: Vault listener certificate from Vault-issued certs and ClusterMesh certs via cert-manager (the cycles described in §5.5/§5.6), a CAPI+CAPD upgrade to v1.15 using `CAPD_DOCKER_NETWORK`, Bank-Vaults and Terraform Vault-config variants, a vmagent-vs-Prometheus-Agent comparison.

---

## 14. Open decisions
| # | Decision | Recommendation |
|---|---|---|
| D1 | CAPI v1.14.5 (this spec) vs v1.15.0 | 1.14.5 now; upgrade as a later exercise |
| D2 | Address plan `10.250/16`, `10.251/16` OK on your network/VPN? | accept unless preflight collides |
| D3 | Vault bootstrap: host script (this spec) vs Bank-Vaults operator | script |
| D4 | Spokes: vmagent (this spec) vs Prometheus Agent | vmagent |
| D5 | shared-services = 1 CP + 3 workers (4 nodes) vs 3 nodes with untainted CP | 4 nodes |
| D6 | Reboot = rebuild | accept |
| D7 | Lab CA via openssl for Vault listeners vs plain HTTP | lab CA (TLS everywhere) |
| D8 | Phase 2 interpretation (adds shared-services and workload-02) | confirm |
| O-5 | Stock WSL kernel sufficient for Cilium? | decided by preflight |
| O-6 | `vmIdleTimeout=-1` validity | use `3600000` unless confirmed |
