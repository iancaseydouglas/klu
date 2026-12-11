# 0010: korb diagnoses the fleet

SPEC section 13 lists korb scenarios as future work. korb is a read-only diagnostics CLI, not a
provisioner, so it cannot take over any part of the bring-up; it can explain a fleet that is not healthy.

What korb lacked for klu, and now has:

- a `kubeconfig` path in `values/<cluster>.json` (klu never writes `~/.kube`);
- provider `capd` for Cluster API Docker nodes;
- a `fleet` layer with rules for Flux, Cluster API, nodes, Cilium BGP sessions and DaemonSets.

Decision: `make diagnose` (`bootstrap/diagnose.sh`) generates `korb.json` and one values file per cluster
under `.state/korb/` from the enabled clusters and runs `korb diagnose` for each. `korb/layers/klu` is
klu's own layer (scope `cluster`): it overrides the `fix` of the fleet rules with klu's commands. korb is
found through `KORB_DIR` (`../korb`) or `KORB_BIN`; nothing in `make up` depends on it.

The rules name API versions (`cluster.x-k8s.io/v1beta2`, `kustomize.toolkit.fluxcd.io/v1`,
`helm.toolkit.fluxcd.io/v2`, `cilium.io/v2`). A rule whose resource the cluster does not serve is skipped,
so a version bump silences a rule instead of failing it.
