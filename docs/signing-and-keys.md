# Key custody: who holds what, and what happens when it goes wrong

The companion to [signing.md](signing.md) (how signing works). This page covers **custody**: where each secret lives, who can use it, and the runbook for rotation and compromise. Homelab scale, one maintainer. The limits are listed at the end.

## Inventory

| Secret | Lives in | Who or what can use it | Exportable |
|---|---|---|---|
| `release-blob` (Ed25519) | Vault transit, homelab-node1 | CI only: `ci-sign-release-blob` policy, `update` on `transit/sign/release-blob` | No (`deletion_allowed=false` too) |
| `cosign` (ECDSA P-256) | Vault transit | CI only: `ci-sign-image` policy, read key + `transit/sign/cosign/sha2-256` | No (`deletion_allowed=false`) |
| `firmware` (Ed25519, MCO-80) | Vault transit | GitLab only: `ci-sign-firmware` policy, `update` on `transit/sign/firmware`. GitHub and Azure tokens can't use it | No (`deletion_allowed=false`) |
| Firmware root CA key (MCO-97, not in use yet) | Offline, encrypted with a passphrase | A human, to sign a new firmware signing CA (3-year validity) | n/a |
| Firmware signing CA key (MCO-97, not in use yet) | Vault `pki-firmware` | GitLab only: `ci-firmware-cert` policy, which can request a 10-minute code signing certificate | No |
| Vault unseal shares (3, threshold 2) | Offline, stored separately by the maintainer | A human, to unseal after a restart or to make a break-glass root | n/a |
| Vault root token | **Does not exist** (revoked after bootstrap) | Re-created only with 2 shares (break-glass) | n/a |
| Homelab CA private key | Offline (encrypted USB or password manager), not on any server | A human, to re-issue the Vault TLS cert (397-day validity) | n/a |
| Public keys and CA cert | `ci/keys/` in Git | Every verifier (GitLab, GitHub Actions, Azure, Jenkins) | Public |

No signing key is stored in any CI system. The L2 keys that used to be GitLab variables were deleted. Their public halves remain as `*-l2-retired.pub` so old artifacts can still be checked.

## How CI gets to sign (and who can't)

GitLab issues a job ID token (`aud=https://vault.homelab.local:8200`). Vault's `jwt-gitlab` role accepts it only if **all** of these hold: the project ID matches, `ref=main`, `ref_type=branch`, and `ref_protected="true"`. It returns a **batch token valid for 5 minutes** with only the two signing policies. Consequences:

- A merge request, a fork or an unprotected branch can't get a token.
- No CI token can export, rotate or delete a key; the image policy can read only key metadata (public key). Denials are tested in `ci/tests/vault-transit-blob-test.sh`.
- Every sign request is written to `/opt/vault/logs/audit.log` (values HMAC'd), which answers "who signed what, when".

**Second signer: GitHub Actions (same keys).** GitHub's job ID token goes to a separate mount, `jwt-github` (one JWT mount trusts one issuer). The role accepts it only if **all** of these hold: `repository_id=1409129642` (the id, not the name, which can be re-registered), `ref=refs/heads/main`, `event_name=push`, `job_workflow_ref` = our workflow file on `main`, and `runner_environment=self-hosted`. Same two policies, same 5-minute batch tokens. Tested in `ci/tests/vault-github-jwt-test.sh` (PR, feature branch, `workflow_dispatch`, another workflow file, GitHub-hosted runner, another repo, wrong audience, expired, wrong issuer and wrong key are all refused).

- GitHub tokens carry **no `ref_protected` claim**. The control that makes "`ref=main`" mean "reviewed and tested" is the `main` ruleset (PR required, required checks `audit-gate` + `build-and-test`, no bypass). If that ruleset is disabled, this signer must be disabled too.
- Verifiers don't change: one `cosign.pub`, one `release-blob.pub`. The audit log shows which mount (`jwt-gitlab`, `jwt-github` or `jwt-azure`) made each sign call.

**Third signer: Azure DevOps (same keys).** The job requests an OIDC token from `System.OidcRequestUri` (`ci/scripts/auth/azure-oidc-token.sh`) and logs in at `jwt-azure`, which trusts only the issuer `https://vstoken.dev.azure.com/<org id>`. The role accepts it only if **all** of these hold: `org_id` and `prj_id` (GUIDs, not names), `def_id=2` (the main pipeline definition), `rpo_id=opstime-labs/mission-control` and `rpo_ref=refs/heads/main`. Claim names come from a real token (`ci/azure/oidc-claims-probe.yml`). Tested in `ci/tests/vault-azure-jwt-test.sh` (another pipeline definition, feature branch, PR ref, another project, another org, foreign issuer, another repo, wrong audience, expired, wrong key, and the token at the GitHub or GitLab mount are all refused). It is weaker than the GitHub signer, and these gaps are real:

- **No pipeline-file claim.** `def_id` pins the pipeline *definition*, not its YAML. A project admin could point definition 2 at another file. The control is who is admin on the project (today only the maintainer).
- **No trigger claim.** A manual run on `main` can sign. It still builds reviewed `main`, but not only automatic runs.
- **Generic audience** (`api://AzureADTokenExchange`, fixed by Azure). It is not Vault-specific, so the audience check protects less.
- **Claims aren't a documented contract.** If Microsoft renames them, login fails closed and signing stops; nothing unsigned is trusted.

## Rotation (planned, roughly yearly or on staff or tooling change)

1. Break-glass root (runbook section "Break-glass root"; needs 2 unseal shares).
2. `vault write -f transit/keys/<key>/rotate`, which creates version N+1.
3. Export the new public key: `TRANSIT_KEY=<key> ci/scripts/sign/vault-export-pubkey.sh` (latest version).
4. In a PR, rename the old `ci/keys/<key>.pub` to `<key>-vN-retired.pub` and add the new one. Until this merges, verification **fails closed**, because the old pinned key refuses new signatures (tested).
5. After the merge: `vault write transit/keys/<key>/config min_encryption_version=N+1`, so a CI token can't ask Vault to sign with the old version.
6. Revoke the root token.

## Compromise playbook

| Suspected | First 5 minutes | Then |
|---|---|---|
| Azure project, pipeline or agent | `vault delete auth/jwt-azure/role/mission-control-release` (stops Azure signing only) | Same as below, for sign calls from `jwt-azure` |
| GitHub repo, workflow or runner | `vault delete auth/jwt-github/role/mission-control-release` (stops GitHub signing only) | Same as below, for sign calls from `jwt-github` |
| GitLab project or runner | `vault delete auth/jwt-gitlab/role/mission-control-release` (stops GitLab signing) | Read audit.log for unexpected sign calls; list digests signed in that window; rotate keys |
| A signing key (e.g. Vault host breached) | Seal Vault: `vault operator seal` (break-glass token) | Rotate both keys; move the public key to `*-revoked.pub` (not retired); re-sign current releases; tell consumers which digests to distrust |
| One unseal share lost or exposed | Nothing breaks (threshold 2) | `vault operator rekey` to a new set (3 shares, threshold 2), then destroy the old shares |
| CA private key | Re-issue CA + Vault cert | Replace `ci/keys/homelab-ca.crt` in a PR |
| Someone edits `ci/keys/` | Review the PR diff: a new key there means "trust a new signer" | (see limits: review is not enforced yet) |

## Known limits

- **One person holds every share.** Shamir protects against losing one share, not against the one share-holder. Real custody spreads the shares across at least 2 people.
- **Software keys.** Vault transit runs without an HSM or auto-unseal. Production would use an HSM- or KMS-backed key and an HA cluster.
- **Changes to `ci/keys/` aren't enforced yet.** There's no CODEOWNERS file or required review, so the trust anchor is only as safe as the maintainer's GitHub account.
- **No revocation list for consumers yet.** Distrusting a digest is a manual step.
- **No transparency log.** Signatures aren't recorded in Rekor, so there's no public record of every signing event; audit.log is the only record.
