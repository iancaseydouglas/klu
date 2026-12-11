#!/usr/bin/env python3
"""Offline model of what Flux does with this repository.

  fleet.py render --phase N --out DIR [--mode bgp|l2] [--routing native|vxlan] [--clusters "a b"] [--charts DIR]

Starts at clusters/local/mgmt/flux, builds every Flux Kustomization path with `kustomize build`,
applies postBuild substitution from tests/fixtures/vars.env (an unknown ${VAR} is an error) and
follows child Kustomizations. Writes DIR/<target>/<owner>.yaml per Kustomization, DIR/graph.json
(objects, dependsOn, targets) and, when --charts is given, renders every HelmRelease with its
merged values into DIR/<target>/helm-<name>.yaml. Phase 0 is the control cluster alone; --clusters
limits the fleet to a subset the way ENABLED_CLUSTERS does; l2 implies vxlan.
"""
import argparse
import base64
import json
import os
import re
import subprocess
import sys
import tempfile

import yaml

ROOT = os.environ.get("KLU_ROOT") or os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
FLUX_KS = "kustomize.toolkit.fluxcd.io"
FLUX_HR = "helm.toolkit.fluxcd.io"
VAR = re.compile(r"\$(\$?)\{([A-Za-z_][A-Za-z0-9_]*)\}")
CLUSTER_SCOPED = {"Namespace", "ClusterRole", "ClusterRoleBinding", "CustomResourceDefinition", "StorageClass",
                  "ClusterIssuer", "ClusterSecretStore", "CiliumLoadBalancerIPPool", "CiliumBGPClusterConfig",
                  "CiliumBGPPeerConfig", "CiliumBGPAdvertisement", "CiliumL2AnnouncementPolicy", "PriorityClass",
                  "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "APIService"}
L2_OVERRIDES = {
    "klu-vars": {"LB_MODE": "l2", "L2_ENABLED": "true", "VAULT_LB_IP": "10.250.200.20", "VM_LB_IP": "10.250.200.30",
                 "GRAFANA_LB_IP": "10.250.200.31", "NODE_ROUTE_CIDRS": ""},
    "klu-vars-shared-services": {"LB_POOL_CIDR": "10.250.200.0/26", "MESH_LB_IP": "10.250.200.10", "ECHO_LB_IP": "10.250.200.50"},
    "klu-vars-workload-01": {"LB_POOL_CIDR": "10.250.200.64/26", "MESH_LB_IP": "10.250.200.74", "ECHO_LB_IP": "10.250.200.114"},
    "klu-vars-workload-02": {"LB_POOL_CIDR": "10.250.200.128/26", "MESH_LB_IP": "10.250.200.138", "ECHO_LB_IP": "10.250.200.178"},
}


VXLAN_OVERRIDES = {"ROUTING_MODE": "vxlan", "CILIUM_ROUTING_MODE": "tunnel", "NATIVE_ROUTING_CIDR": "",
                   "AUTO_DIRECT_NODE_ROUTES": "false", "BPF_MASQUERADE": "false", "BPF_HOST_LEGACY_ROUTING": "false",
                   "NODE_ROUTE_CIDRS": "10.251.0.0/16"}
CLUSTERS = ("shared-services", "workload-01", "workload-02")
PHASE1_CLUSTERS = ("workload-01",)


class Failure(Exception):
    pass


def load_fixtures(path, phase, mode, routing="native", clusters=None):
    maps = {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            name, kv = line.split(" ", 1)
            key, value = kv.split("=", 1)
            maps.setdefault(name, {})[key] = value
    maps["klu-vars"]["KLU_PHASE"] = str(phase)
    if mode == "l2" or routing == "vxlan":
        maps["klu-vars"].update(VXLAN_OVERRIDES)
    if mode == "l2":
        for name, over in L2_OVERRIDES.items():
            maps[name].update(over)
    enabled = CLUSTERS if clusters is None else tuple(clusters)
    present = [c for c in CLUSTERS if c in enabled and phase >= 1 and (phase >= 2 or c in PHASE1_CLUSTERS)]
    for c in CLUSTERS:
        maps["klu-vars"]["CLUSTER_DIR_" + c.upper().replace("-", "_")] = c if c in present else "disabled"
    maps["klu-vars"]["MESH_CLUSTERS"] = "[%s]" % ", ".join(
        "{name: %s, port: 2379, ips: [%s]}" % (c, maps["klu-vars-" + c]["MESH_LB_IP"]) for c in present)
    return maps


def kustomize_build(path):
    full = os.path.join(ROOT, path)
    if not os.path.isfile(os.path.join(full, "kustomization.yaml")):
        raise Failure("%s has no kustomization.yaml" % path)
    res = subprocess.run(["kustomize", "build", full], capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise Failure("kustomize build %s failed: %s" % (path, res.stderr.strip()))
    return [d for d in yaml.safe_load_all(res.stdout) if d]


def substitute(doc, variables, where):
    annotations = (doc.get("metadata") or {}).get("annotations") or {}
    if annotations.get("kustomize.toolkit.fluxcd.io/substitute") == "disabled":
        return doc
    text = yaml.safe_dump(doc, sort_keys=False, width=1000000)
    missing = set()

    def repl(match):
        if match.group(1):
            return "${" + match.group(2) + "}"
        if match.group(2) not in variables:
            missing.add(match.group(2))
            return match.group(0)
        return variables[match.group(2)]

    text = VAR.sub(repl, text)
    if missing:
        raise Failure("%s: %s/%s uses undefined variable(s) %s" % (
            where, doc.get("kind"), (doc.get("metadata") or {}).get("name"), ", ".join(sorted(missing))))
    return yaml.safe_load(text)


def group_of(doc):
    api = doc.get("apiVersion", "")
    return api.split("/")[0] if "/" in api else ""


def child_vars(spec, fixtures):
    post = spec.get("postBuild")
    if post is None:
        return None
    variables = {}
    for ref in post.get("substituteFrom") or []:
        if ref["name"] not in fixtures:
            raise Failure("substituteFrom %s has no fixture in tests/fixtures/vars.env" % ref["name"])
        variables.update(fixtures[ref["name"]])
    variables.update({k: str(v) for k, v in (post.get("substitute") or {}).items()})
    return variables


def target_of(spec):
    ref = ((spec.get("kubeConfig") or {}).get("secretRef") or {}).get("name")
    if not ref:
        return "mgmt"
    if not ref.endswith("-kubeconfig"):
        raise Failure("kubeConfig secret %s does not follow <cluster>-kubeconfig" % ref)
    return ref[: -len("-kubeconfig")]


def expand(owner, path, variables, target, target_ns, fixtures, state):
    docs = kustomize_build(path)
    out = []
    for doc in docs:
        if variables is not None:
            doc = substitute(doc, variables, "%s (%s)" % (owner, path))
        meta = doc.setdefault("metadata", {})
        if target_ns and doc.get("kind") not in CLUSTER_SCOPED:
            meta["namespace"] = target_ns
        out.append(doc)
    state["objects"].append({"owner": owner, "target": target, "path": path, "docs": out})
    for doc in out:
        if doc.get("kind") == "Kustomization" and group_of(doc) == FLUX_KS:
            name = doc["metadata"]["name"]
            spec = doc["spec"]
            if name in state["kustomizations"]:
                raise Failure("Kustomization %s is defined twice" % name)
            state["kustomizations"][name] = {
                "owner": owner,
                "target": target_of(spec),
                "path": spec["path"],
                "dependsOn": [d["name"] for d in spec.get("dependsOn") or []],
                "spec": spec,
            }
            expand(name, spec["path"].lstrip("./"), child_vars(spec, fixtures), target_of(spec),
                   spec.get("targetNamespace"), fixtures, state)
        if doc.get("kind") == "HelmRelease" and group_of(doc) == FLUX_HR:
            state["helmreleases"][doc["metadata"]["name"]] = {"owner": owner, "doc": doc}


def find(state, kind, name):
    for entry in state["objects"]:
        if entry["target"] != "mgmt":
            continue
        for doc in entry["docs"]:
            if doc.get("kind") == kind and doc["metadata"].get("name") == name:
                return doc
    return None


def set_path(values, dotted, value):
    node = values
    parts = dotted.split(".")
    for part in parts[:-1]:
        node = node.setdefault(part, {})
    node[parts[-1]] = value


def merge(base, over):
    for key, value in over.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            merge(base[key], value)
        else:
            base[key] = value
    return base


_FIXTURE_CA = []


def fixture_ca():
    """A throwaway CA generated per run, standing in for the Secret klu-cilium-ca (never written to the repo)."""
    if not _FIXTURE_CA:
        with tempfile.TemporaryDirectory() as tmp:
            key, crt = os.path.join(tmp, "ca.key"), os.path.join(tmp, "ca.crt")
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=fixture",
                            "-addext", "basicConstraints=critical,CA:TRUE", "-keyout", key, "-out", crt],
                           capture_output=True, check=True)
            pair = {}
            for label, path in (("cert", crt), ("key", key)):
                with open(path, "rb") as fh:
                    pair[label] = base64.b64encode(fh.read()).decode()
        _FIXTURE_CA.append(yaml.safe_dump({"tls": {"ca": pair}}))
    return _FIXTURE_CA[0]


def helm_values(name, spec, fixtures, state):
    values = {}
    for ref in spec.get("valuesFrom") or []:
        key = ref.get("valuesKey", "values.yaml")
        data = None
        if ref["kind"] == "ConfigMap" and ref["name"] in fixtures:
            data = fixtures[ref["name"]].get(key)
        elif ref["kind"] == "Secret" and ref["name"] == "klu-cilium-ca":
            data = fixture_ca()
        else:
            doc = find(state, ref["kind"], ref["name"])
            if doc is not None:
                data = (doc.get("data") or {}).get(key)
        if data is None:
            if ref.get("optional"):
                continue
            raise Failure("HelmRelease %s: valuesFrom %s/%s key %s not found" % (name, ref["kind"], ref["name"], key))
        if ref.get("targetPath"):
            set_path(values, ref["targetPath"], data)
        else:
            merge(values, yaml.safe_load(data) or {})
    merge(values, spec.get("values") or {})
    return values


def render_helm(state, fixtures, charts, out):
    rendered = []
    for name, entry in sorted(state["helmreleases"].items()):
        spec = entry["doc"]["spec"]
        ref = spec["chartRef"]
        source = find(state, ref["kind"], ref["name"])
        if source is None:
            raise Failure("HelmRelease %s: chartRef %s/%s not found" % (name, ref["kind"], ref["name"]))
        chart = "%s-%s.tgz" % (source["spec"]["url"].rsplit("/", 1)[1], source["spec"]["ref"]["tag"])
        chart_path = os.path.join(charts, chart)
        if not os.path.isfile(chart_path):
            raise Failure("HelmRelease %s: chart %s missing in %s" % (name, chart, charts))
        values = helm_values(name, spec, fixtures, state)
        target = target_of(spec)
        os.makedirs(os.path.join(out, target), exist_ok=True)
        values_file = os.path.join(out, target, "values-%s.yaml" % name)
        with open(values_file, "w", encoding="utf-8") as fh:
            yaml.safe_dump(values, fh, sort_keys=False)
        cmd = ["helm", "template", spec.get("releaseName", name), chart_path, "--namespace", spec["targetNamespace"],
               "--kube-version", "1.36.4", "--include-crds", "--skip-tests", "-f", values_file]
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            raise Failure("helm template for %s failed: %s" % (name, res.stderr.strip()))
        docs = [d for d in yaml.safe_load_all(res.stdout) if d]
        crds = [d for d in docs if d.get("kind") == "CustomResourceDefinition"]
        with open(os.path.join(out, target, "helm-%s.yaml" % name), "w", encoding="utf-8") as fh:
            yaml.safe_dump_all([d for d in docs if d.get("kind") != "CustomResourceDefinition"], fh, sort_keys=False, width=1000000)
        if crds:
            os.makedirs(os.path.join(out, "crds"), exist_ok=True)
            with open(os.path.join(out, "crds", "%s.yaml" % chart[:-4]), "w", encoding="utf-8") as fh:
                yaml.safe_dump_all(crds, fh, sort_keys=False, width=1000000)
        rendered.append({"name": name, "target": target, "chart": chart, "values": values_file})
    return rendered


WORKLOADS = {"Deployment", "DaemonSet", "StatefulSet", "Job", "CronJob", "Pod"}


def images_of(doc):
    found = set()

    def walk(node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "image" and isinstance(value, str):
                    found.add(value)
                else:
                    walk(value)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    if isinstance(doc, dict) and doc.get("kind") in WORKLOADS:
        walk(doc)
    return found


def render(phase, mode, out, charts, routing="native", clusters=None):
    fixtures = load_fixtures(os.path.join(ROOT, "tests/fixtures/vars.env"), phase, mode, routing, clusters)
    state = {"objects": [], "kustomizations": {}, "helmreleases": {}}
    expand("bootstrap", "clusters/local/mgmt/flux", None, "mgmt", None, fixtures, state)
    os.makedirs(out, exist_ok=True)
    for entry in state["objects"]:
        directory = os.path.join(out, entry["target"])
        os.makedirs(directory, exist_ok=True)
        with open(os.path.join(directory, "%s.yaml" % entry["owner"]), "a", encoding="utf-8") as fh:
            yaml.safe_dump_all(entry["docs"], fh, sort_keys=False, width=1000000)
    graph = {
        "phase": phase,
        "mode": mode,
        "routing": fixtures["klu-vars"]["ROUTING_MODE"],
        "kustomizations": {k: {x: v[x] for x in ("owner", "target", "path", "dependsOn")} | {
            "wait": v["spec"].get("wait", False),
            "healthChecks": len(v["spec"].get("healthChecks") or []),
            "fields": sorted(v["spec"].keys()),
            "prune": v["spec"].get("prune"),
        } for k, v in state["kustomizations"].items()},
        "helmreleases": {k: {"owner": v["owner"], "target": target_of(v["doc"]["spec"]),
                             "chartRef": v["doc"]["spec"]["chartRef"]["name"]} for k, v in state["helmreleases"].items()},
        "applied": [{"owner": e["owner"], "target": e["target"], "kind": d.get("kind"), "apiVersion": d.get("apiVersion"),
                     "name": d["metadata"].get("name"), "namespace": d["metadata"].get("namespace")}
                    for e in state["objects"] for d in e["docs"]],
    }
    images = set()
    for entry in state["objects"]:
        for doc in entry["docs"]:
            images |= images_of(doc)
    if charts:
        graph["rendered"] = render_helm(state, fixtures, charts, out)
        for item in graph["rendered"]:
            with open(os.path.join(out, item["target"], "helm-%s.yaml" % item["name"]), encoding="utf-8") as fh:
                for doc in yaml.safe_load_all(fh):
                    images |= images_of(doc)
    graph["images"] = sorted(images)
    with open(os.path.join(out, "graph.json"), "w", encoding="utf-8") as fh:
        json.dump(graph, fh, indent=1)
    return graph


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("render")
    r.add_argument("--phase", type=int, required=True, choices=range(0, 6))
    r.add_argument("--mode", default="bgp", choices=["bgp", "l2"])
    r.add_argument("--routing", default="native", choices=["native", "vxlan"])
    r.add_argument("--clusters")
    r.add_argument("--out", required=True)
    r.add_argument("--charts")
    args = parser.parse_args(argv)
    try:
        graph = render(args.phase, args.mode, args.out, args.charts, args.routing,
                       None if args.clusters is None else args.clusters.split())
    except Failure as err:
        print("FAIL: %s" % err)
        return 1
    print("ok: phase %d mode %s: %d Kustomizations, %d HelmReleases, %d objects" % (
        args.phase, args.mode, len(graph["kustomizations"]), len(graph["helmreleases"]), len(graph["applied"])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
