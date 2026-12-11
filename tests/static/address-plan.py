#!/usr/bin/env python3
"""Address-plan invariants (SPEC section 2) and agreement between config/klu.env and every file that repeats a number from it."""
import ipaddress
import itertools
import os
import re
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fleet  # noqa: E402

ROOT = fleet.ROOT
FAILS = []


def check(ok, message):
    if not ok:
        FAILS.append(message)


def load_env(path):
    env = {}
    with open(os.path.join(ROOT, path), encoding="utf-8") as fh:
        for line in fh:
            m = re.match(r'^([A-Z0-9_]+)="(.*)"$', line.strip())
            if m:
                env[m.group(1)] = m.group(2)
    return env


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as fh:
        return fh.read()


def net(text):
    return ipaddress.ip_network(text, strict=True)


def key(cluster, field):
    return "%s_%s" % (cluster.upper().replace("-", "_"), field)


def main():
    env = load_env("config/klu.env")
    clusters = env["CLUSTERS"].split()
    bridge, dyn, infra = net(env["BRIDGE_SUBNET"]), net(env["BRIDGE_IP_RANGE"]), net(env["INFRA_RANGE"])
    lb_bgp, lb_l2 = net(env["LB_BGP_SUPERNET"]), net(env["LB_L2_RANGE"])
    pod_super = net(env["POD_SUPERNET"])

    ranges = {"bridge": bridge, "lb-bgp": lb_bgp, "mgmt-pods": net(env["MGMT_POD_CIDR"]), "mgmt-services": net(env["MGMT_SVC_CIDR"])}
    for c in clusters:
        ranges["%s-pods" % c] = net(env[key(c, "POD_CIDR")])
        ranges["%s-services" % c] = net(env[key(c, "SVC_CIDR")])
    for (an, a), (bn, b) in itertools.combinations(ranges.items(), 2):
        check(not a.overlaps(b), "%s %s overlaps %s %s" % (an, a, bn, b))

    check(dyn.subnet_of(bridge), "BRIDGE_IP_RANGE is not inside BRIDGE_SUBNET")
    check(infra.subnet_of(bridge) and not infra.overlaps(dyn), "INFRA_RANGE must be inside the bridge and outside the dynamic range")
    check(ipaddress.ip_address(env["BRIDGE_GATEWAY"]) in bridge, "BRIDGE_GATEWAY is not inside BRIDGE_SUBNET")
    for name in ("ZOT_IP", "FRR_IP"):
        check(ipaddress.ip_address(env[name]) in infra, "%s is not inside INFRA_RANGE" % name)
    check(env["ZOT_IP"] != env["FRR_IP"], "ZOT_IP equals FRR_IP")
    check(dyn.subnet_of(net(env["FRR_LISTEN_RANGE"])), "FRR_LISTEN_RANGE does not cover BRIDGE_IP_RANGE")
    check(lb_l2.subnet_of(bridge) and not lb_l2.overlaps(dyn) and not lb_l2.overlaps(infra),
          "LB_L2_RANGE must be inside the bridge and outside the dynamic and infra ranges")
    check(env["LB_MODE"] in ("bgp", "l2"), "LB_MODE must be bgp or l2")
    check(env["ROUTING_MODE"] in ("native", "vxlan"), "ROUTING_MODE must be native or vxlan")
    check(env["ROUTING_MODE"] == "vxlan" or env["LB_MODE"] == "bgp", "ROUTING_MODE=native needs LB_MODE=bgp")
    for name in ("AUTO_DIRECT_NODE_ROUTES", "BPF_MASQUERADE", "BPF_HOST_ROUTING"):
        check(env[name] in ("true", "false"), "%s must be true or false" % name)
    check(env["UP_PHASE"] in "012345" and len(env["UP_PHASE"]) == 1, "UP_PHASE must be 0..5")
    enabled = env["ENABLED_CLUSTERS"].split()
    check(set(enabled) <= set(clusters) and len(set(enabled)) == len(enabled), "ENABLED_CLUSTERS must be a subset of CLUSTERS")
    check(set(env["PHASE1_CLUSTERS"].split()) <= set(clusters), "PHASE1_CLUSTERS must be a subset of CLUSTERS")
    for c in clusters:
        check(net(env[key(c, "POD_CIDR")]).subnet_of(pod_super), "%s POD_CIDR is outside POD_SUPERNET %s" % (c, pod_super))
    for name, other in list(ranges.items()):
        if not name.endswith("-pods") or name == "mgmt-pods":
            check(not pod_super.overlaps(other), "POD_SUPERNET %s overlaps %s %s" % (pod_super, name, other))

    check(len(set(clusters)) == len(clusters), "cluster names are not unique")
    ids = [int(env[key(c, "ID")]) for c in clusters]
    asns = [env[key(c, "ASN")] for c in clusters]
    check(len(set(ids)) == len(ids) and all(1 <= i <= 255 for i in ids), "cluster ids must be unique and within 1..255")
    check(len(set(asns + [env["FRR_ASN"]])) == len(asns) + 1, "ASNs (clusters and FRR) are not unique")
    for c in clusters:
        check(len(c) <= 32 and re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", c) is not None, "cluster name %s is not a valid Cilium cluster name" % c)

    for mode, supernet in (("BGP", lb_bgp), ("L2", lb_l2)):
        pools = {c: net(env[key(c, mode + "_POOL")]) for c in clusters}
        reserved = []
        for c, pool in pools.items():
            check(pool.subnet_of(supernet), "%s %s pool %s is outside %s" % (c, mode, pool, supernet))
            for field in ("MESH_IP", "ECHO_IP"):
                ip = env[key(c, "%s_%s" % (mode, field))]
                reserved.append(ip)
                check(ipaddress.ip_address(ip) in pool, "%s %s_%s %s is outside its pool %s" % (c, mode, field, ip, pool))
        for a, b in itertools.combinations(clusters, 2):
            check(not pools[a].overlaps(pools[b]), "%s pools of %s and %s overlap" % (mode, a, b))
        for field in ("VAULT_IP", "VM_IP", "GRAFANA_IP"):
            ip = env["%s_%s" % (mode, field)]
            reserved.append(ip)
            check(ipaddress.ip_address(ip) in pools["shared-services"], "%s_%s %s is outside the shared-services pool" % (mode, field, ip))
        check(len(set(reserved)) == len(reserved), "%s reserved LoadBalancer IPs are not unique" % mode)

    for c in clusters:
        cluster = yaml.safe_load(read("clusters/local/%s/cluster.yaml" % c))
        spec = cluster["spec"]
        check(cluster["metadata"]["name"] == c, "clusters/local/%s/cluster.yaml names another cluster" % c)
        check(spec["clusterNetwork"]["pods"]["cidrBlocks"] == [env[key(c, "POD_CIDR")]], "%s Cluster pod CIDR differs from klu.env" % c)
        check(spec["clusterNetwork"]["services"]["cidrBlocks"] == [env[key(c, "SVC_CIDR")]], "%s Cluster service CIDR differs from klu.env" % c)
        check(spec["topology"]["controlPlane"]["replicas"] == 1, "%s must have exactly one control-plane replica" % c)
        check(str(spec["topology"]["workers"]["machineDeployments"][0]["replicas"]) == env[key(c, "WORKERS")], "%s worker count differs from klu.env" % c)
        values = yaml.safe_load(read("clusters/local/%s/cilium-values.yaml" % c))
        check(values == {"cluster": {"name": c, "id": int(env[key(c, "ID")])}}, "clusters/local/%s/cilium-values.yaml must hold exactly cluster.name and cluster.id from klu.env" % c)
        selector = yaml.safe_load(read("clusters/local/mgmt/clusters/%s.yaml" % c))
        check(selector["metadata"]["name"] == c + "-cluster" and selector["spec"]["path"] == "./clusters/local/${CLUSTER_DIR_%s}" % c.upper().replace("-", "_")
              and selector["spec"]["postBuild"]["substitute"] == {"CLUSTER": c}, "clusters/local/mgmt/clusters/%s.yaml does not select cluster %s through CLUSTER_DIR" % (c, c))
    listed = yaml.safe_load(read("clusters/local/mgmt/clusters/kustomization.yaml"))["resources"]
    check(sorted(listed) == sorted(c + ".yaml" for c in clusters), "clusters/local/mgmt/clusters must hold one selector per cluster of CLUSTERS")

    for path in ["infrastructure/base/cilium/values.yaml", "infrastructure/base/cilium-mesh/configmap.yaml", "infrastructure/base/hubble/configmap.yaml"]:
        text = read(path)
        for word in ("clusterPoolIPv4PodCIDRList", "podCIDR", "10."):
            check(word not in text, "%s redefines a pod CIDR (%s); the Cluster object is the only place" % (path, word))
    base = yaml.safe_load(read("infrastructure/base/cilium/values.yaml").replace("${L2_ENABLED}", "false"))
    check(base.get("routingMode") == "${CILIUM_ROUTING_MODE}" and base.get("ipv4NativeRoutingCIDR") == "${NATIVE_ROUTING_CIDR}",
          "Cilium routingMode and ipv4NativeRoutingCIDR must come from klu-vars")
    check(base.get("ipam", {}).get("mode") == "kubernetes", "Cilium must run ipam.mode kubernetes")
    check(base.get("kubeProxyReplacement") is True, "Cilium must set kubeProxyReplacement: true")

    frr = read("config/frr/frr.conf")
    check("router bgp %s\n" % env["FRR_ASN"] in frr, "frr.conf ASN differs from FRR_ASN")
    check(" bgp router-id %s\n" % env["FRR_IP"] in frr, "frr.conf router-id differs from FRR_IP")
    check(" bgp listen range %s peer-group CILIUM\n" % env["FRR_LISTEN_RANGE"] in frr, "frr.conf listen range differs from FRR_LISTEN_RANGE")
    check("hostname %s\n" % env["FRR_NAME"] in frr, "frr.conf hostname differs from FRR_NAME")
    for line in (" no bgp ebgp-requires-policy\n", " neighbor CILIUM remote-as external\n", "  maximum-paths 8\n"):
        check(line in frr, "frr.conf lacks '%s'" % line.strip())

    kind = yaml.safe_load(read("config/kind/mgmt.yaml"))
    check(kind["name"] == env["MGMT_CLUSTER"], "config/kind/mgmt.yaml name differs from MGMT_CLUSTER")
    check(kind["networking"]["podSubnet"] == env["MGMT_POD_CIDR"] and kind["networking"]["serviceSubnet"] == env["MGMT_SVC_CIDR"],
          "config/kind/mgmt.yaml subnets differ from klu.env")
    check(any(m["hostPath"] == "/var/run/docker.sock" for m in kind["nodes"][0]["extraMounts"]), "config/kind/mgmt.yaml does not mount docker.sock")

    zot = "%s:%s" % (env["ZOT_IP"], env["ZOT_PORT"])
    check('"port": "%s"' % env["ZOT_PORT"] in read("config/zot/config.json"), "config/zot/config.json port differs from ZOT_PORT")
    classes = list(yaml.safe_load_all(read("cluster-classes/docker-base/clusterclass.yaml")))
    files = {}
    for doc in classes:
        if doc["kind"] == "KubeadmControlPlaneTemplate":
            files["control-plane"] = doc["spec"]["template"]["spec"]["kubeadmConfigSpec"]["files"]
            init = doc["spec"]["template"]["spec"]["kubeadmConfigSpec"]["initConfiguration"]
            check(init.get("skipPhases") == ["addon/kube-proxy"], "KubeadmControlPlaneTemplate must skip addon/kube-proxy")
        if doc["kind"] == "KubeadmConfigTemplate":
            files["worker"] = doc["spec"]["template"]["spec"]["files"]
    for registry in ("docker.io", "ghcr.io", "quay.io", "registry.k8s.io"):
        hosts = read("config/containerd/hosts/%s/hosts.toml" % registry)
        check('[host."http://%s/v2/%s"]' % (zot, registry) in hosts, "config/containerd/hosts/%s/hosts.toml does not point at %s" % (registry, zot))
        check("override_path = true" in hosts, "config/containerd/hosts/%s/hosts.toml lacks override_path" % registry)
        for role in ("control-plane", "worker"):
            match = [f for f in files.get(role, []) if f["path"] == "/etc/containerd/certs.d/%s/hosts.toml" % registry]
            check(len(match) == 1 and match[0]["content"] == hosts, "ClusterClass %s hosts.toml for %s differs from config/containerd/hosts" % (role, registry))
    check("oci://%s/klu/fleet" % zot in read("clusters/local/mgmt/flux/ocirepository.yaml"), "OCIRepository klu does not use %s" % zot)
    for doc in yaml.safe_load_all(read("clusters/local/mgmt/charts/charts.yaml")):
        check(doc["spec"]["url"].startswith("oci://%s/klu/charts/" % zot), "chart source %s does not use %s" % (doc["metadata"]["name"], zot))
    transit = yaml.safe_load(read("clusters/local/mgmt/transit/helmrelease.yaml"))
    check(str(transit["spec"]["values"]["server"]["service"]["nodePort"]) == env["TRANSIT_NODEPORT"], "Transit nodePort differs from TRANSIT_NODEPORT")

    path = os.path.join(ROOT, "tests/fixtures/vars.env")
    for mode, routing in (("BGP", "native"), ("BGP", "vxlan"), ("L2", "vxlan")):
        maps = fleet.load_fixtures(path, 5, mode.lower(), routing)
        native = routing == "native"
        routes = [env["LB_BGP_SUPERNET"]] if mode == "BGP" else []
        want = {"FRR_IP": env["FRR_IP"], "FRR_ASN": env["FRR_ASN"], "ZOT_ADDR": zot,
                "VAULT_LB_IP": env[mode + "_VAULT_IP"], "VM_LB_IP": env[mode + "_VM_IP"], "GRAFANA_LB_IP": env[mode + "_GRAFANA_IP"],
                "LB_MODE": mode.lower(), "L2_ENABLED": "true" if mode == "L2" else "false",
                "ROUTING_MODE": routing, "CILIUM_ROUTING_MODE": "native" if native else "tunnel",
                "NATIVE_ROUTING_CIDR": env["POD_SUPERNET"] if native else "",
                "AUTO_DIRECT_NODE_ROUTES": env["AUTO_DIRECT_NODE_ROUTES"] if native else "false",
                "BPF_MASQUERADE": env["BPF_MASQUERADE"] if native else "false",
                "BPF_HOST_LEGACY_ROUTING": ("false" if env["BPF_HOST_ROUTING"] == "true" else "true") if native else "false",
                "NODE_ROUTE_CIDRS": " ".join(routes + ([env["POD_SUPERNET"]] if native else [])),
                "MESH_CLUSTERS": "[%s]" % ", ".join("{name: %s, port: 2379, ips: [%s]}" % (c, env[key(c, mode + "_MESH_IP")]) for c in clusters)}
        where = "%s/%s" % (mode.lower(), routing)
        for c in clusters:
            want["CLUSTER_DIR_" + c.upper().replace("-", "_")] = c
            per = {"CLUSTER_ID": env[key(c, "ID")], "LOCAL_ASN": env[key(c, "ASN")], "POD_CIDR": env[key(c, "POD_CIDR")],
                   "LB_POOL_CIDR": env[key(c, mode + "_POOL")], "MESH_LB_IP": env[key(c, mode + "_MESH_IP")],
                   "ECHO_LB_IP": env[key(c, mode + "_ECHO_IP")]}
            for k, v in per.items():
                check(maps["klu-vars-" + c].get(k) == v, "fixture klu-vars-%s %s (%s) is %s, klu.env says %s" % (c, k, where, maps["klu-vars-" + c].get(k), v))
        for k, v in want.items():
            check(maps["klu-vars"].get(k) == v, "fixture klu-vars %s (%s) is %s, klu.env says %s" % (k, where, maps["klu-vars"].get(k), v))
    control = fleet.load_fixtures(path, 0, "bgp")["klu-vars"]
    check(all(control["CLUSTER_DIR_" + c.upper().replace("-", "_")] == "disabled" for c in clusters) and control["MESH_CLUSTERS"] == "[]",
          "phase 0 fixtures must disable every cluster")

    if FAILS:
        for message in FAILS:
            print("FAIL: %s" % message)
        return 1
    print("ok: address plan holds and %d clusters agree with config/klu.env" % len(clusters))
    return 0


if __name__ == "__main__":
    sys.exit(main())
