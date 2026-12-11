# 0005: Vault roles bind audience `vault`; Hubble has its own ClusterIssuer

**Audience.** cert-manager and External Secrets request short-lived ServiceAccount tokens for Vault's
Kubernetes auth. Such a token carries a non-default audience, and Vault's TokenReview only succeeds when
the role names an audience the token has. `ClusterIssuer` and `ClusterSecretStore` therefore request the
extra audience `vault` (`serviceAccountRef.audiences`), and `bootstrap/vault-onboard.sh` writes
`audience=vault` on every role.

**Hubble issuer.** SPEC 5.9 points Hubble at `ClusterIssuer klu-vault` and at the PKI role `klu-hubble`.
A Vault issuer signs through exactly one role path, and `klu-vault` uses `pki_int/sign/klu-workloads`,
which must not allow `*.cilium.io`. Decision: a second issuer `klu-vault-hubble` (same auth, path
`pki_int/sign/klu-hubble`); the Cilium values in `infrastructure/base/hubble` reference it. The policy
`pki-issue` allows both paths.

**Test login.** Each cluster has a ServiceAccount `klu-system/klu-verify` bound to a role with a
policy that allows only `auth/token/lookup-self`; `verify.sh phase3` logs in with it to prove the mount
works before any consumer exists.
