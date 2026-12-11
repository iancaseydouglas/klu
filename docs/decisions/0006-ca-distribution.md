# 0006: CA bundles travel through `klu-vars`

SPEC 5.6 step 5 seeds a ConfigMap `klu-vault-ca` into each cluster from the bootstrap script. Two CAs are
in play and consumers need them in different places:

- the **lab CA** signs Vault's listener certificates; cert-manager and External Secrets need it to talk
  to Vault;
- the **PKI root** (`klu root`, inside Vault) signs workload certificates; vmagent and Grafana need it to
  trust VictoriaMetrics.

Decision: `vars-sync.sh` publishes both as base64 in `klu-vars` (`LAB_CA_B64`, `PKI_ROOT_CA_B64`; empty
until the files exist). Flux writes them where they are needed: `caBundle` of the ClusterIssuers,
ConfigMap `klu-system/klu-vault-ca` (used by the ClusterSecretStore's `caProvider`), ConfigMap
`observability/klu-ca`. There is no per-cluster seeding step to forget, and a rebuilt Vault propagates its
new root with `make vars-sync`.
