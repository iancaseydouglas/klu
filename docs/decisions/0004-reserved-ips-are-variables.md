# 0004: Reserved LoadBalancer IPs are substituted

SPEC 2 reserves LoadBalancer IPs so that consumer configuration is static, and SPEC 5.4 asks for an L2
fallback behind one variable in which the pools move to `10.250.200.0/24`. Those two only fit together if
the reserved IPs are not written into manifests.

Decision: `config/klu.env` holds both address sets (`*_BGP_*`, `*_L2_*`; the L2 range is cut into one /26
per cluster). `vars-sync.sh` publishes the set for the current `LB_MODE` in `klu-vars` and
`klu-vars-<cluster>`; manifests use `${VAULT_LB_IP}`, `${MESH_LB_IP}` and so on. The structural differences
are two directories, `infrastructure/base/cilium-config/bgp` (with `klu-lb-routes`; see [0009](0009-native-routing-through-frr.md) for the routes it carries now) and `.../l2` (with the
`CiliumL2AnnouncementPolicy`), selected by `${LB_MODE}` in the path. `l2announcements.enabled` follows
`${L2_ENABLED}`; `devices: eth0` and the raised client rate limit are set in both modes to keep the two
renders close.

The mode is fixed at build time, because the Vault listener certificate carries the Vault IP as a SAN;
`up.sh` refuses to change it on a running fleet.
