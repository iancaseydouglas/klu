# 0008: Clusters are switches; phase 0 is the control cluster

SPEC section 8 starts at phase 1 with `workload-01` already in it, and the phase directories named the
clusters, so the control cluster could not be built alone and a cluster could not be left out.

Decision:

- **Phase 0** is the control cluster: network, registry, `klu-mgmt`, Cluster API, Flux, the chart sources
  and the ClusterClass. `make control`, `UP_PHASE=0` or `bootstrap/up.sh --control-only`.
- `CLUSTERS` in `config/klu.env` is the set of defined clusters (address plan, directory, tests).
  `ENABLED_CLUSTERS` is the subset to create. The phase directories no longer name clusters. Each defined
  cluster has a Kustomization `<cluster>-cluster` (`clusters/local/mgmt/clusters/`) whose path is
  `./clusters/local/${CLUSTER_DIR_<CLUSTER>}`. `vars-sync.sh` writes the cluster's directory name there
  when the cluster is enabled and present in the phase, and `disabled` otherwise;
  `clusters/local/disabled` holds one placeholder ConfigMap, so switching a cluster off prunes it.
- The peer list of ClusterMesh is the value `MESH_CLUSTERS` in `klu-vars` (YAML flow syntax, enabled
  clusters only), not three fixed entries.
- Every key of `config/klu.env` can be overridden by an environment variable of the same name.
  `up.sh` records `ENABLED_CLUSTERS`, `LB_MODE` and `ROUTING_MODE` in `.state/`; every other script reads
  the recorded value unless the environment says otherwise, so `make verify` after
  `make up ENABLED_CLUSTERS=workload-01` checks one cluster.
- Phases 3 to 5 need `shared-services`. Without it `up.sh` stops at phase 2 with a warning, and refuses
  to continue if a higher phase is already recorded.

Consequences:

- `cilium-config` (BGP peering, LoadBalancer pool, node routes) and FRR moved from phase 2 to phase 1,
  because native routing ([0009](0009-native-routing-through-frr.md)) needs them as soon as a cluster has
  two nodes. Phase 2 now adds only the other clusters, ClusterMesh and the demo workloads.
- The placeholder exists because an empty kustomization was not verified to reconcile cleanly.
- Adding a cluster that is not defined still means a directory, a selector and an address block; the
  address-plan test fails until all three agree.
