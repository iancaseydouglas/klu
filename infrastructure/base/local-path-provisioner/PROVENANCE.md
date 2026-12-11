# Provenance

| File | Source | sha256 |
|---|---|---|
| `upstream/local-path-storage.yaml` | https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.38/deploy/local-path-storage.yaml | `85003e103b1582ec3e745ed89b3f6d9f92b669c8cab5324b9016014200d23fe8` |

The file is vendored unmodified. `kustomization.yaml` marks the StorageClass as default and
labels the namespace for privileged Pod Security (the helper pods use hostPath volumes).
