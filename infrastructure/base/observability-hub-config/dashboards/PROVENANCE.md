# Dashboard provenance

All files are vendored unmodified from the sources below.

| File | Source | sha256 |
|---|---|---|
| `cilium-agent.json` | https://raw.githubusercontent.com/cilium/cilium/v1.20.5/install/kubernetes/cilium/files/cilium-agent/dashboards/cilium-dashboard.json | `3db6e8e9addb6161d06422145921633f21ca31c789486f81561c69be57250939` |
| `cilium-operator.json` | https://raw.githubusercontent.com/cilium/cilium/v1.20.5/install/kubernetes/cilium/files/cilium-operator/dashboards/cilium-operator-dashboard.json | `c68e74395e5bd8068cb19a911730e2302e5e812e224b07f5dca725b4cfb4c2e2` |
| `hubble.json` | https://raw.githubusercontent.com/cilium/cilium/v1.20.5/install/kubernetes/cilium/files/hubble/dashboards/hubble-dashboard.json | `d6aad930a6f0604e67cf0821287f64df5e8f97b15a5d2d1b8ef96e4c20efcfa4` |
| `flux-cluster.json` | https://raw.githubusercontent.com/fluxcd/flux2-monitoring-example/7ab65dc8b90f7a6751d88f18bbb4e1bee33bf334/monitoring/configs/dashboards/cluster.json | `2a52d416ca7fee166c7703524332d3c8e586808c21ff5679a259c9dd744ed309` |
| `vault.json` | https://grafana.com/api/dashboards/12904/revisions/2/download | `e81b7ec53e7d841353263eb22b9e4a41720d1a99ae6889432ff1f31adb8a3c73` |
| `cert-manager.json` | https://grafana.com/api/dashboards/20842/revisions/3/download | `a763aa244c456ce087ac275af4fa97043947c630842e8fa6cc4dfe825155f9e2` |

The Flux dashboard stays empty until the Flux controllers on `klu-mgmt` are scraped; the
spokes cover only the three Cluster API clusters.
