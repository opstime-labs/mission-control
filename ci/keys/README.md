# Pinned public keys (trust anchors)

The verify job trusts only the public keys in this folder. Private keys never enter the repo.

| File | Verifies | Private key lives in |
|---|---|---|
| `cosign.pub` | Container image signatures (by digest) | Vault transit key `cosign` (ECDSA P-256), non-exportable, used via `hashivault://cosign`. Fingerprint `f948d8d0e192d072` |
| `cosign-l2-retired.pub` | Images signed before step 4 only. Not used by the pipeline | Retired: CI variables deleted |
| `release-blob.pub` | Raw release tarball `.sig` | Vault transit key `release-blob`, non-exportable (Level 3). Fingerprint `79e3f770e9e3db2e` |
| `homelab-ca.crt` | TLS certificate of `vault.homelab.local` (CA SHA-256 `5A:04:6E:AE:51:89:78:2C...`) | CA private key kept offline (`infra/vault/README.md`) |
| `release-blob-l2-retired.pub` | Tarballs signed before Level 3 only. Not used by the pipeline | Retired: CI variable deleted, private key destroyed |

## Setup
Both keys are created inside Vault by `infra/vault/bootstrap.sh` and exported as public only with `ci/scripts/vault-export-pubkey.sh` (runbook step 4). Check a fingerprint: `openssl pkey -pubin -in <file> -outform DER | sha256sum | cut -c1-16`.

Never paste private key values into chat, issues or logs.

## Why this matters
A public key fetched next to the artifact proves nothing: an attacker would ship their own.
Here the anchor is pinned in Git, and changes to `ci/keys/` should require review.

## Known limits
- No signing key is stored in GitLab. CI can only ask Vault to sign, from protected main, with a 5-minute token.
- One key per purpose, no expiry or revocation list yet.
- Verification runs on the CI runner. The Pi pulls by the verified digest but does not re-verify on device.
