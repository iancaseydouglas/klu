# Decisions

Records of where the build departs from, or adds to, [SPEC.md](../SPEC.md), and of what live runs teach.
Add a file per decision; when a live gate forces a change (for example switching to `LB_MODE=l2`), record
which check failed and what the diagnostics showed.

| # | Decision |
|---|---|
| [0001](0001-cilium-release-does-not-wait.md) | The Cilium HelmRelease does not use Helm's wait; a gate Kustomization checks the workloads |
| [0002](0002-phases-and-stack-templates.md) | Phases are Flux paths; one stack template is instantiated per cluster |
| [0003](0003-charts-and-artifact-through-zot.md) | Helm charts are pushed to Zot next to the fleet artifact |
| [0004](0004-reserved-ips-are-variables.md) | Reserved LoadBalancer IPs are substituted, so `LB_MODE` is one switch |
| [0005](0005-vault-auth-audience-and-hubble-issuer.md) | Vault roles bind audience `vault`; Hubble has its own ClusterIssuer |
| [0006](0006-ca-distribution.md) | CA bundles travel through `klu-vars`, not through per-cluster seeding |
| [0007](0007-registry-cache-survives-down.md) | `make down` keeps the registry cache volume |
| [0008](0008-clusters-are-switches-and-phase-zero.md) | Clusters are switches (`ENABLED_CLUSTERS`); phase 0 is the control cluster alone |
| [0009](0009-native-routing-through-frr.md) | Native routing through FRR is the default; VXLAN is a switch (`ROUTING_MODE`) |
| [0010](0010-korb-diagnoses-the-fleet.md) | korb diagnoses the fleet (`make diagnose`) |
