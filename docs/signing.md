# Release signing and verify-before-deploy (GitLab reference pipeline)

Key custody, rotation and compromise response: [signing-and-keys.md](signing-and-keys.md).

Status: Level 3. Both the release tarball (manifest) and the container image are signed by keys that live in Vault; CI logs in with its GitLab ID token and holds no signing key.

## Level 3: tarball signing in Vault
- `ci/scripts/sign/vault-sign-blob.sh`: sends a small file to Vault `transit/sign/release-blob`, writes a raw Ed25519 `.sig`.
- What gets signed is the checksum manifest (`<tarball>.sha256`), not the tarball: the SHA256SUMS pattern. Vault rejects JSON strings over 1 MiB, and the first real pipeline hit that limit. `verify-release.sh` checks the manifest signature, the file name in it, then the tarball hash. `tamper-test-release.sh` proves a modified tarball, a rewritten manifest, and a manifest for another file are all refused.
- `ci/scripts/sign/vault-export-pubkey.sh`: one-time export of the public key to PEM for `ci/keys/`.
- `infra/vault/policies/ci-sign-release-blob.hcl`: the CI token may sign with that one key, nothing else.
- `ci/tests/vault-transit-blob-test.sh`: against a throwaway dev Vault, proves sign, verify, tamper refusal, seven denied actions for the CI token, and that rotation needs a reviewed `ci/keys/` update.

## Raw release SBOM and provenance (MCO-55)
`publish-raw.sh` now uploads three more files next to the tarball, and `verify-before-deploy.sh` downloads and checks them from Nexus:

| File | What it is |
|---|---|
| `<tarball>.cdx.json` | CycloneDX SBOM of `publish_raw/` (`sbom-raw.sh`): NuGet packages from `*.deps.json` (Trivy `fs`) plus first-party `sensor_hal` with the SHA-256 of `libsensor_hal.so`. No OS packages are in the archive, so the C library is recorded as "from the target host". |
| `<tarball>.provenance.json` | in-toto Statement v1 with a SLSA provenance v1 predicate (`lib/make_provenance.py`). Subject: tarball name + SHA-256. Records the git commit, the **builder image digest** (`DOTNET_BUILDER_IMAGE`, refused unless pinned by digest), the CI tool and run URL, and the SBOM as a byproduct by SHA-256. |
| `<tarball>.provenance.json.sig` | Ed25519 signature from the same Vault `release-blob` key. One signature covers origin and SBOM. |

`verify-release-provenance.sh` checks the signature, then the subject name and digest, the SBOM digest, that the SBOM is CycloneDX and lists `sensor_hal`, and that commit and builder digest are present. `tamper-test-provenance.sh` proves that a changed tarball, an edited SBOM, an edited provenance (swapped builder digest) and a provenance for another file name are all refused. Local test: `ci/tests/release-provenance-test.sh`.

Honest scope: the pipeline writes the provenance about itself, in the same job that publishes. It is SLSA-format, signed provenance, not a SLSA Build Level 3 claim (that needs a provenance generator isolated from the build steps). The builder digest is the one the pipeline is configured with. `build-and-test.sh` verifies and runs exactly that digest, but the provenance itself does not prove it. Jenkins writes the SBOM and provenance but cannot sign them (no Vault identity).

## Evolution (how signing got here)
| Level | Where the private key lives | What it protects against | What it does not | Evidence |
|---|---|---|---|---|
| 1. By hand | A file on my laptop (`openssl pkeyutl`) | Tampered file: hash + signature, not hash alone | Anyone with the laptop file can sign | Lab notes, not in this repo |
| 2. CI variables | Protected + masked GitLab variable, decoded to a temp file per job | Tampered artifact, wrong key, deploy of unverified image | Anyone who can run a job on `main` can copy the key and sign forever | Git tag `signing-level-2` (PRs 45-48), pipeline #50; scripts kept in [`signing-reference/`](signing-reference/) |
| 3. Vault transit | Inside Vault, non-exportable | Key theft from CI: the job gets a 5-minute sign-only token, only on protected `main`, every request audited | Vault software key, not HSM; single node, manual unseal | PRs 49-51 (tarball), step 4 PR (image), pipeline #53 |

The Level 2 path was removed, not left behind a flag: a switch back to the CI-variable key would be a downgrade path, and the old key would have to stay in GitLab.

## Flow
1. `publish_artifacts`: the job gets a GitLab ID token, exchanges it for a 5-minute Vault token (`vault-login.sh`), Vault signs the tarball's `.sha256` manifest (`vault-sign-blob.sh`), the job checks it against the pinned key (`verify-release.sh`), then uploads tarball + `.sha256` + `.sha256.sig` to Nexus.
2. `build_and_push_image`: multi-arch push, then `scan-image-digest.sh` runs Trivy on the **pushed digest** once per architecture (`linux/amd64`, `linux/arm64`, pulled from Nexus with `--image-src remote`). Only if every platform passes is the digest exported as `IMAGE_REF` (`image@sha256:...`), so stage 4.1 has nothing to sign otherwise: signed implies scanned, for both architectures.
3. `sign_image`: logs in to Vault, then `cosign sign --key hashivault://cosign` on the digest. cosign sends only the payload's SHA-256 to Vault `transit/sign/cosign/sha2-256`; empty signing config (no public Rekor upload).
4. `verify_release` (`ci/scripts/verify/verify-before-deploy.sh`; run again at the start of the deploy job after the approval wait, and right before deploy on GitHub and Azure): pulls from the registry/Nexus and verifies against `ci/keys/*.pub`. Fails closed if anything is missing. Runs a tamper test (one flipped byte must be refused).
5. `rrr_gate`: manual release approval, offered only after verification passed, so the approver signs off on a verified artifact.
6. `deploy_sil`: Ansible deploys `image@digest`, so the Pi runs exactly the verified image.

## Why sign the digest, not the tag
Tags are mutable: `:42-abc1234` can be re-pushed. A digest is the content hash of the manifest, so signature, verification and deployment all name the same bytes.

## Demo (2 minutes)
- Green pipeline: show `VERIFIED:` lines in `verify_release`.
- Tamper: `TAMPER TEST PASSED: modified file was refused` in the same log.
- Wrong key: replace `ci/keys/release-blob.pub` on a branch with another key -> verify fails.

## Limits 
- Homelab trust model. Vault is single node with manual unseal; after a reboot signing fails until unsealed.
- No transparency log, so verification uses `--insecure-ignore-tlog` (nothing was logged at signing time). The registry is read and written over HTTPS, checked against the homelab CA ([nexus-tls.md](nexus-tls.md)).
- `STANDALONE_SSH` deploy path still deploys by tag.
- The image is pushed as `:<release>-candidate` only, before the digest scan. A failing scan or refused signing leaves an unsigned **candidate** in Nexus, but no release tag points at it. `promote-image.sh` verifies the signature, then points `:<release>` and `:latest` at the same digest (crane, no rebuild). Jenkins has no signer, so it promotes after the scan alone (`ALLOW_UNSIGNED_PROMOTE=true`, warned in the log). Old candidate tags are not cleaned up yet.
- GitLab, GitHub Actions and Azure DevOps scan by digest and sign (same Vault keys, one OIDC role each; Azure's binding is weaker, see [signing-and-keys.md](signing-and-keys.md)). Jenkins scans by digest but doesn't sign: it has no OIDC identity Vault can trust.
- This is artifact signing, not hardware secure boot. The firmware-style image for the Pi has its own certificates and its own check on the device: [firmware-signing.md](firmware-signing.md).
