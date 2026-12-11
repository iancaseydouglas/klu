# 0009: Native routing through FRR is the default; VXLAN is a switch

SPEC 5.4 and 5.5 keep BGP out of the pod data path: pods cross nodes and clusters in VXLAN, because
"BGP Control Plane does not program the datapath". The question was whether BGP can carry pod traffic
between nodes so that the tunnel becomes optional.

Findings (Cilium 1.20.5 documentation and chart):

- Cilium does not install routes it learns over BGP. Peering the nodes with each other changes nothing.
  The routing documentation names the two ways native routing gets its routes: a router that knows them,
  or `autoDirectNodeRoutes` for nodes on one L2 segment.
- FRR already learns every node's pod CIDR (`CiliumBGPAdvertisement klu-pod-cidr`) and installs it. What
  was missing is the same thing that was missing for LoadBalancer IPs: nodes do not send to FRR.
- ClusterMesh in native mode requires a native-routing CIDR that covers the pod CIDRs of all clusters and
  pod-to-pod IP connectivity between clusters.
- `bpf.masquerade` needs kube-proxy replacement, which the fleet has. eBPF host routing skips netfilter in
  the node and with it the DNAT to Docker's embedded resolver (cilium/cilium#23283, #32489).
- No option makes a node free of iptables rules.

Decision:

- `ROUTING_MODE=native` (default): `routingMode: native`, `ipv4NativeRoutingCIDR: ${POD_SUPERNET}`
  (`10.8.0.0/13`, checked to contain every pod CIDR), `bpf.masquerade: true`,
  `bpf.hostLegacyRouting: true`. `klu-lb-routes` installs `POD_SUPERNET via FRR` next to the LoadBalancer
  route (`NODE_ROUTE_CIDRS`). Pod traffic between nodes and between clusters goes through FRR.
- `ROUTING_MODE=vxlan` renders the previous datapath unchanged.
- `AUTO_DIRECT_NODE_ROUTES`, `BPF_MASQUERADE` and `BPF_HOST_ROUTING` are values in `config/klu.env`.
- Native routing requires `LB_MODE=bgp`. `l2` exists for hosts where routing through FRR fails, and
  native routing uses the same path.
- The mode is fixed at build time, like `LB_MODE`.

Not decided here: Cilium on `klu-mgmt`. It still runs kindnet and kube-proxy.

Status: static gates only. `verify.sh phase1` checks the routing mode, the node route, FRR's pod routes
and `cilium-health` between nodes. Record the first live result here.
