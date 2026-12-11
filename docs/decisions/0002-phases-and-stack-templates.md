# 0002: Phases are Flux paths; one stack template per cluster

SPEC section 8 wants five cumulative, independently verifiable phases, and section 6 a directory per cluster.

- `klu-root` (applied by `bootstrap/flux.sh`) applies `klu-fleet`, whose path is
  `clusters/local/mgmt/phase${KLU_PHASE}`. `KLU_PHASE` is a key of the ConfigMap `klu-vars`, written by
  `bootstrap/vars-sync.sh`. The recorded phase only goes up: `make phase1` on a phase 5 fleet removes nothing.
- Each phase directory includes the previous one, so a phase is the diff it adds.
- The per-cluster objects (about fifteen Flux Kustomizations per cluster) are written once, under
  `clusters/local/stack/`, with `${CLUSTER}` in names and references. `clusters/local/<cluster>/stack.yaml`
  instantiates them with `postBuild.substitute.CLUSTER`. Three copies that differ in one word would drift.
- `clusters/local/<cluster>/` keeps what is really per cluster: the `Cluster` object and the Cilium
  name and id.

Consequences:

- Flux variable substitution is load-bearing. Shell snippets inside manifests use `$VAR`, never
  `${VAR}`; the vendored dashboards carry `kustomize.toolkit.fluxcd.io/substitute: disabled`.
  `tests/static/fleet.py` models the substitution and fails on any variable without a value.
- Host-side steps are ordered against Flux with gates: `<cluster>-vault-onboarded` is a Kustomization
  whose health check is the ConfigMap that `bootstrap/vault-onboard.sh` writes. This is how "onboarding
  runs before the phase 4 objects reconcile" (SPEC 5.7) holds without timing assumptions.
- Dependents name the gate, not the release: `shared-services-vault-ready`, `<cluster>-cilium-ready`.
