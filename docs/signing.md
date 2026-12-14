# Release signing and verify-before-deploy (GitLab reference pipeline)

Status: Level 2 (keys in protected CI variables) is live. Level 3 (Vault-held keys) is in progress: step 1 adds Vault transit signing scripts and a local test; the pipeline does not use them yet.

## Level 3, step 1: tarball signing in Vault (local only)
- `ci/scripts/vault-sign-blob.sh`: sends the file to Vault `transit/sign/release-blob`, writes the same raw `.sig` as Level 2, so `verify-blob.sh` is unchanged.
- `ci/scripts/vault-export-pubkey.sh`: one-time export of the public key to PEM for `ci/keys/`.
- `infra/vault/policies/ci-sign-release-blob.hcl`: the CI token may sign with that one key, nothing else.
- `ci/tests/vault-transit-blob-test.sh`: against a throwaway dev Vault, proves sign, verify, tamper refusal, seven denied actions for the CI token, and that rotation needs a reviewed `ci/keys/` update.

## Flow
1. `stage_3_publish_raw`: tarball + `.sha256` + Ed25519 `.sig` uploaded to Nexus (`ci/scripts/sign-blob.sh`).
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
- Homelab trust model; keys in CI variables until Level 3.
- No transparency log, so verification uses `--insecure-ignore-tlog` (nothing was logged at signing time). `--allow-http-registry` is needed because Nexus serves the registry over plain HTTP on the homelab network.
- `STANDALONE_SSH` deploy path still deploys by tag.
- This is artifact signing, not hardware secure boot.
