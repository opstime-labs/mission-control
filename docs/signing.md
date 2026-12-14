# Release signing and verify-before-deploy (GitLab reference pipeline)

Status: Level 3 in progress. The release tarball is signed by Vault (key never leaves Vault, CI logs in with its GitLab ID token). The container image is still signed with a cosign key held in CI variables (Level 2) until step 4.

## Level 3: tarball signing in Vault
- `ci/scripts/vault-sign-blob.sh`: sends a small file to Vault `transit/sign/release-blob`, writes a raw Ed25519 `.sig`.
- What gets signed is the checksum manifest (`<tarball>.sha256`), not the tarball: the SHA256SUMS pattern. Vault rejects JSON strings over 1 MiB, and the first real pipeline hit that limit. `verify-release.sh` checks the manifest signature, the file name in it, then the tarball hash. `tamper-test-release.sh` proves a modified tarball, a rewritten manifest, and a manifest for another file are all refused.
- `ci/scripts/vault-export-pubkey.sh`: one-time export of the public key to PEM for `ci/keys/`.
- `infra/vault/policies/ci-sign-release-blob.hcl`: the CI token may sign with that one key, nothing else.
- `ci/tests/vault-transit-blob-test.sh`: against a throwaway dev Vault, proves sign, verify, tamper refusal, seven denied actions for the CI token, and that rotation needs a reviewed `ci/keys/` update.

## Evolution (how signing got here)
| Level | Where the private key lives | What it protects against | What it does not | Evidence |
|---|---|---|---|---|
| 1. By hand | A file on my laptop (`openssl pkeyutl`) | Tampered file: hash + signature, not hash alone | Anyone with the laptop file can sign | Lab notes, not in this repo |
| 2. CI variables | Protected + masked GitLab variable, decoded to a temp file per job | Tampered artifact, wrong key, deploy of unverified image | Anyone who can run a job on `main` can copy the key and sign forever | Tag [`signing-level-2`](../../-/tags/signing-level-2) (PRs 45-48), pipeline #50; script kept in [`signing-reference/level2-sign-blob.sh`](signing-reference/level2-sign-blob.sh) |
| 3. Vault transit | Inside Vault, non-exportable | Key theft from CI: the job gets a 5-minute sign-only token, only on protected `main`, every request audited | Vault software key, not HSM; single node, manual unseal | PRs 49-51, pipeline #53 |

The Level 2 path was removed, not left behind a flag: a switch back to the CI-variable key would be a downgrade path, and the old key would have to stay in GitLab.

## Flow
1. `stage_3_publish_raw`: the job gets a GitLab ID token, exchanges it for a 5-minute Vault token (`vault-login-gitlab.sh`), Vault signs the tarball's `.sha256` manifest (`vault-sign-blob.sh`), the job checks it against the pinned key (`verify-release.sh`), then uploads tarball + `.sha256` + `.sha256.sig` to Nexus.
2. `stage_4_container_gate`: multi-arch push; the pushed manifest digest is exported as `IMAGE_REF` (`image@sha256:...`).
3. `stage_4_1_sign_image`: `cosign sign` on the digest, key-based, with an empty signing config (no public Rekor upload).
4. `stage_4_2_verify_release`: pulls from the registry/Nexus and verifies against `ci/keys/*.pub`. Fails closed if anything is missing. Runs a tamper test (one flipped byte must be refused).
5. `stage_4_3_rrr_gate`: manual release approval, offered only after verification passed, so the approver signs off on a verified artifact.
6. `stage_5_deploy_sil`: Ansible deploys `image@digest`, so the Pi runs exactly the verified image.

## Why sign the digest, not the tag
Tags are mutable: `:42-abc1234` can be re-pushed. A digest is the content hash of the manifest, so signature, verification and deployment all name the same bytes.

## Demo (2 minutes)
- Green pipeline: show `VERIFIED:` lines in `stage_4_2_verify_release`.
- Tamper: `TAMPER TEST PASSED: modified file was refused` in the same log.
- Wrong key: replace `ci/keys/release-blob.pub` on a branch with another key -> verify fails.

## Limits (say these out loud in an interview)
- Homelab trust model. Vault is single node with manual unseal; after a reboot signing fails until unsealed. The cosign key is still in CI variables until step 4.
- No transparency log, so verification uses `--insecure-ignore-tlog` (nothing was logged at signing time). `--allow-http-registry` is needed because Nexus serves the registry over plain HTTP on the homelab network.
- `STANDALONE_SSH` deploy path still deploys by tag.
- This is artifact signing, not hardware secure boot.
