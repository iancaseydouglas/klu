# 0001: The Cilium HelmRelease does not use Helm's wait

SPEC 5.2 asks for `wait: true` on the Cilium HelmRelease. With ClusterMesh enabled that deadlocks:

- Helm's wait treats a `LoadBalancer` Service without an address as not ready.
- `clustermesh-apiserver` gets its address from a `CiliumLoadBalancerIPPool`.
- The pool is a custom resource whose CRD the Cilium operator registers at runtime, so it can only be
  applied after Cilium is installed (`<cluster>-cilium-config` depends on Cilium).

So the release would wait for an object that is applied only after the release is Ready.

Decision: `install.disableWait` and `upgrade.disableWait` are set on `<cluster>-cilium`. Readiness is
checked by `<cluster>-cilium-ready`, a Kustomization with `kubeConfig` and `healthChecks` on the `cilium`
DaemonSet and the `cilium-operator` Deployment. Everything that needs Cilium depends on that gate.
The mesh has its own gate, `<cluster>-mesh-ready` (SPEC section 7 already draws it that way).
The same pattern is used for Vault (`shared-services-vault-ready`), where SPEC 5.6 asks for it.

A second reason: with Helm's wait, a slow first image pull ends in a timeout and a remediation cycle that
uninstalls the CNI.
