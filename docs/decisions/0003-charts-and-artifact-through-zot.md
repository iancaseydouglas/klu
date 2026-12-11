# 0003: Helm charts are pushed to Zot next to the fleet artifact

SPEC 5.3 moves the manifests into Zot so that nothing depends on GitHub at runtime. HelmRepository
sources would keep seven chart repositories on the internet as runtime dependencies.

Decision: `bootstrap/push.sh` downloads each chart of `config/charts.lock` once, verifies its sha256 and
pushes it to `oci://10.250.128.2:5000/klu/charts/<name>`. HelmReleases use `chartRef` to an
`OCIRepository` (`clusters/local/mgmt/charts/`). Chart versions are pinned in one file with checksums, and
a rebuild with a warm `.cache/charts` needs no chart repository.
