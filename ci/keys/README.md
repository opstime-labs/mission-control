# Pinned public keys (trust anchors)

The verify job trusts only the public keys in this folder. Private keys never enter the repo.

| File | Verifies | Private key lives in |
|---|---|---|
| `cosign.pub` | Container image signatures (by digest) | GitLab CI variable `COSIGN_PRIVATE_KEY_B64` + `COSIGN_PASSWORD` |
| `release-blob.pub` | Raw release tarball `.sig` | Vault transit key `release-blob`, non-exportable (Level 3). Fingerprint `79e3f770e9e3db2e` |
| `homelab-ca.crt` | TLS certificate of `vault.homelab.local` (CA SHA-256 `5A:04:6E:AE:51:89:78:2C...`) | CA private key kept offline (`infra/vault/README.md`) |
| `release-blob-l2-retired.pub` | Tarballs signed before Level 3 only. Not used by the pipeline | Retired: CI variable deleted, private key destroyed |

## Level 2 setup, still used for cosign until step 4 (on my workstation, outside the repo)
```bash
mkdir -p ~/mc-keys && cd ~/mc-keys && chmod 700 .
# 1. cosign key pair (prompts for a password; store it in your password manager)
cosign generate-key-pair                     # -> cosign.key, cosign.pub
# 2. Value for GitLab (Settings > CI/CD > Variables: Protected + Masked, single line)
base64 -w0 cosign.key        # -> COSIGN_PRIVATE_KEY_B64
# 3. Commit ONLY the .pub file into ci/keys/
```
Never paste private key values into chat, issues or logs.

## Why this matters
A public key fetched next to the artifact proves nothing: an attacker would ship their own.
Here the anchor is pinned in Git, and changes to `ci/keys/` should require review.

The tarball key is created inside Vault and exported as public only: `ci/scripts/vault-export-pubkey.sh` (see `infra/vault/README.md`). Check: `openssl pkey -pubin -in ci/keys/release-blob.pub -outform DER | sha256sum | cut -c1-16`.

## Known limits
- The cosign key still sits in CI variables until step 4. The tarball key does not: CI can only ask Vault to sign, from protected main, with a 5-minute token.
- One key per purpose, no expiry or revocation list yet.
- Verification runs on the CI runner. The Pi pulls by the verified digest but does not re-verify on device.
