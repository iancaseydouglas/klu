#!/usr/bin/env python3
"""config/versions.env is the single source of version truth; every other file that repeats a pin must agree."""
import os
import re
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fleet  # noqa: E402

ROOT = fleet.ROOT
FAILS = []

TOOLS = {"kustomize": "KUSTOMIZE_VERSION", "helm": "HELM_VERSION", "flux": "FLUX_VERSION", "kubeconform": "KUBECONFORM_VERSION",
         "shellcheck": "SHELLCHECK_VERSION", "gitleaks": "GITLEAKS_VERSION", "yq": "YQ_VERSION", "bats": "BATS_VERSION",
         "yamllint": "YAMLLINT_VERSION", "kubectl": "KUBERNETES_VERSION", "kind": "KIND_VERSION", "clusterctl": "CAPI_VERSION",
         "cilium": "CILIUM_CLI_VERSION"}
CHARTS = {"cilium": "CILIUM_VERSION", "vault": "VAULT_CHART_VERSION", "cert-manager": "CERT_MANAGER_VERSION",
          "external-secrets": "EXTERNAL_SECRETS_VERSION", "victoria-metrics-single": "VM_SINGLE_CHART_VERSION",
          "victoria-metrics-agent": "VM_AGENT_CHART_VERSION", "grafana": "GRAFANA_CHART_VERSION"}
SPEC_PINS = ["KUBERNETES_VERSION", "KIND_VERSION", "CAPI_VERSION", "FLUX_VERSION", "CILIUM_VERSION", "CILIUM_CLI_VERSION",
             "FRR_VERSION", "ZOT_VERSION", "VAULT_VERSION", "VAULT_CHART_VERSION", "CERT_MANAGER_VERSION",
             "EXTERNAL_SECRETS_VERSION", "LOCAL_PATH_VERSION", "VM_SINGLE_CHART_VERSION", "VM_AGENT_CHART_VERSION",
             "GRAFANA_CHART_VERSION", "HELM_VERSION", "KUSTOMIZE_VERSION", "KUBECONFORM_VERSION", "SHELLCHECK_VERSION",
             "YAMLLINT_VERSION", "GITLEAKS_VERSION", "YQ_VERSION", "BATS_VERSION"]


def check(ok, message):
    if not ok:
        FAILS.append(message)


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as fh:
        return fh.read()


def lock(path):
    rows = []
    for line in read(path).splitlines():
        if line.strip() and not line.startswith("#"):
            rows.append(line.split())
    return rows


def main():
    env = dict(re.findall(r'^([A-Z0-9_]+)="(.*)"$', read("config/versions.env"), re.M))

    seen = set()
    for _group, name, version, _fmt, url, sha in lock("config/tools.lock"):
        seen.add(name)
        check(re.fullmatch(r"[0-9a-f]{64}", sha) is not None, "tools.lock: %s has no sha256" % name)
        if name in TOOLS:
            check(version == env[TOOLS[name]], "tools.lock: %s is %s, versions.env %s=%s" % (name, version, TOOLS[name], env[TOOLS[name]]))
            check(version.lstrip("v") in url, "tools.lock: the %s URL does not contain %s" % (name, version))
    check(set(TOOLS) <= seen, "tools.lock lacks: %s" % ", ".join(sorted(set(TOOLS) - seen)))

    charts = {}
    for name, version, _repo, sha in lock("config/charts.lock"):
        charts[name] = version
        check(re.fullmatch(r"[0-9a-f]{64}", sha) is not None, "charts.lock: %s has no sha256" % name)
    check(set(charts) == set(CHARTS), "charts.lock must list exactly: %s" % ", ".join(sorted(CHARTS)))
    for name, var in CHARTS.items():
        check(charts.get(name) == env[var], "charts.lock: %s is %s, versions.env %s=%s" % (name, charts.get(name), var, env[var]))
    sources = {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(read("clusters/local/mgmt/charts/charts.yaml"))}
    for name, version in charts.items():
        spec = sources.get("chart-" + name)
        check(spec is not None and spec["ref"]["tag"] == version and spec["url"].endswith("/" + name),
              "clusters/local/mgmt/charts/charts.yaml: chart-%s must point at %s tag %s" % (name, name, version))
    check(len(sources) == len(charts), "clusters/local/mgmt/charts/charts.yaml lists a chart that charts.lock does not")

    node = env["KIND_NODE_IMAGE"]
    check(("kindest/node:%s@sha256:" % env["KUBERNETES_VERSION"]) in node, "KIND_NODE_IMAGE is not kindest/node:%s by digest" % env["KUBERNETES_VERSION"])
    check(yaml.safe_load(read("config/kind/mgmt.yaml"))["nodes"][0]["image"] == node, "config/kind/mgmt.yaml image differs from KIND_NODE_IMAGE")
    machine_images = [d["spec"]["template"]["spec"]["backend"]["docker"]["customImage"]
                      for d in yaml.safe_load_all(read("cluster-classes/docker-base/clusterclass.yaml")) if d["kind"] == "DevMachineTemplate"]
    check(machine_images == [node, node], "ClusterClass DevMachineTemplates must both use KIND_NODE_IMAGE")
    for c in ("shared-services", "workload-01", "workload-02"):
        cluster = yaml.safe_load(read("clusters/local/%s/cluster.yaml" % c))
        check(cluster["spec"]["topology"]["version"] == env["KUBERNETES_VERSION"], "%s topology.version differs from KUBERNETES_VERSION" % c)
    check("--kube-version\", \"%s\"" % env["KUBERNETES_VERSION"].lstrip("v") in read("tests/static/fleet.py"), "tests/static/fleet.py renders for another Kubernetes version")

    check(":%s@sha256:" % env["FRR_VERSION"] in env["FRR_IMAGE"], "FRR_IMAGE does not carry FRR_VERSION and a digest")
    check(":%s@sha256:" % env["ZOT_VERSION"] in env["ZOT_IMAGE"], "ZOT_IMAGE does not carry ZOT_VERSION and a digest")
    for var in ("BUSYBOX_IMAGE", "CURL_IMAGE"):
        check("@sha256:" in env[var], "%s is not pinned by digest" % var)
        check("klu-vars %s=%s\n" % (var, env[var]) in read("tests/fixtures/vars.env"), "tests/fixtures/vars.env %s differs from versions.env" % var)
    check("rancher/local-path-provisioner:%s\n" % env["LOCAL_PATH_VERSION"] in read("infrastructure/base/local-path-provisioner/upstream/local-path-storage.yaml"),
          "vendored local-path-provisioner manifest is not %s" % env["LOCAL_PATH_VERSION"])
    check(("local-path-provisioner/%s/" % env["LOCAL_PATH_VERSION"]) in read("infrastructure/base/local-path-provisioner/PROVENANCE.md"),
          "local-path-provisioner PROVENANCE.md names another version")

    images = read("config/images.lock")
    for needle, var in ((":v%s" % env["CILIUM_VERSION"], "CILIUM_VERSION"), ("hashicorp/vault:%s" % env["VAULT_VERSION"], "VAULT_VERSION"),
                        ("cert-manager-controller:%s" % env["CERT_MANAGER_VERSION"], "CERT_MANAGER_VERSION"),
                        ("external-secrets:v%s" % env["EXTERNAL_SECRETS_VERSION"], "EXTERNAL_SECRETS_VERSION"),
                        ("victoria-metrics:%s" % env["VM_APP_VERSION"], "VM_APP_VERSION"), ("vmagent:%s" % env["VM_APP_VERSION"], "VM_APP_VERSION")):
        check(needle in images, "config/images.lock has no image matching %s (%s)" % (needle, var))

    spec = read("docs/SPEC.md")
    for var in SPEC_PINS:
        check(env[var] in spec or env[var].lstrip("v") in spec, "docs/SPEC.md does not mention %s=%s" % (var, env[var]))

    if FAILS:
        for message in FAILS:
            print("FAIL: %s" % message)
        return 1
    print("ok: %d tools, %d charts, images, manifests and docs agree with config/versions.env" % (len(TOOLS), len(CHARTS)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
