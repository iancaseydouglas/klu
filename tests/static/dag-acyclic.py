#!/usr/bin/env python3
"""Flux dependency graph rules (SPEC section 7), checked on the rendered fleet of every phase."""
import os
import re
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fleet  # noqa: E402

FAILS = []
REQUIRED_FIELDS = ("interval", "retryInterval", "timeout", "prune", "sourceRef", "path")
VAULT_SIDE = re.compile(r"vault|cert-manager|external-secrets|observability|hubble")


def check(ok, message):
    if not ok:
        FAILS.append(message)


def closure(graph, name, seen=None):
    seen = set() if seen is None else seen
    for dep in graph[name]["dependsOn"]:
        if dep in graph and dep not in seen:
            seen.add(dep)
            closure(graph, dep, seen)
    return seen


def find_cycle(graph):
    state = {}

    def visit(node, trail):
        state[node] = 1
        for dep in graph[node]["dependsOn"]:
            if dep not in graph:
                continue
            if state.get(dep) == 1:
                return trail + [node, dep]
            if dep not in state:
                found = visit(dep, trail + [node])
                if found:
                    return found
        state[node] = 2
        return None

    for node in graph:
        if node not in state:
            found = visit(node, [])
            if found:
                return found
    return None


def examine(phase, mode, routing="native", clusters=None):
    with tempfile.TemporaryDirectory() as out:
        graph = fleet.render(phase, mode, out, None, routing, clusters)["kustomizations"]
    where = "phase %d (%s, %s%s)" % (phase, mode, routing, "" if clusters is None else ", clusters " + " ".join(clusters))
    for name, ks in graph.items():
        for dep in ks["dependsOn"]:
            check(dep in graph, "%s: %s dependsOn %s, which does not exist" % (where, name, dep))
        for field in REQUIRED_FIELDS:
            check(field in ks["fields"], "%s: %s does not set %s" % (where, name, field))
        check(ks["prune"] is True, "%s: %s must set prune: true" % (where, name))
        check(ks["wait"] is True or ks["healthChecks"] > 0, "%s: %s needs wait: true or explicit healthChecks" % (where, name))
        if "config" in name and ks["target"] != "mgmt":
            check(len(ks["dependsOn"]) > 0, "%s: %s applies custom resources but depends on nothing that installs their CRDs" % (where, name))
    cycle = find_cycle(graph)
    check(cycle is None, "%s: dependency cycle %s" % (where, " -> ".join(cycle or [])))
    if cycle:
        return len(graph)
    for name in graph:
        deps = closure(graph, name)
        if re.search(r"-(cluster-ready|cilium|cilium-ready|cilium-config)$", name):
            bad = sorted(d for d in deps if VAULT_SIDE.search(d))
            check(not bad, "%s: %s must depend on nothing but the cluster, but reaches %s" % (where, name, ", ".join(bad)))
        if VAULT_SIDE.search(name) and name not in ("klu-root", "klu-fleet"):
            check(any(d.endswith("-cilium-ready") for d in deps), "%s: %s does not depend on Cilium being ready" % (where, name))
    return len(graph)


def main():
    total = 0
    try:
        for phase in range(0, 6):
            total += examine(phase, "bgp")
        total += examine(5, "l2")
        total += examine(5, "bgp", "vxlan")
        total += examine(2, "bgp", "native", ["workload-01"])
    except fleet.Failure as err:
        print("FAIL: %s" % err)
        return 1
    if FAILS:
        for message in FAILS:
            print("FAIL: %s" % message)
        return 1
    print("ok: dependency graph acyclic and rule-conformant across 6 phases (%d Kustomizations examined)" % total)
    return 0


if __name__ == "__main__":
    sys.exit(main())
