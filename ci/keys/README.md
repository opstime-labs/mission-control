# Pinned public keys (trust anchors)

The verify job trusts only the public keys in this folder. Private keys never enter the repo.

| File | Verifies | Private key lives in |
|---|---|---|
| `cosign.pub` | Container image signatures (by digest) | GitLab CI variable `COSIGN_PRIVATE_KEY_B64` + `COSIGN_PASSWORD` |
| `release-blob.pub` | Raw release tarball `.sig` | GitLab CI variable `RELEASE_BLOB_KEY_B64` |

## One-time setup (on your workstation, outside the repo)
```bash
mkdir -p ~/mc-keys && cd ~/mc-keys && chmod 700 .
# 1. cosign key pair (prompts for a password; store it in your password manager)
cosign generate-key-pair                     # -> cosign.key, cosign.pub
# 2. Ed25519 key for the tarball
openssl genpkey -algorithm ed25519 -out release-blob.key
openssl pkey -in release-blob.key -pubout -out release-blob.pub
# 3. Values for GitLab (Settings > CI/CD > Variables: Protected + Masked, single line)
base64 -w0 cosign.key        # -> COSIGN_PRIVATE_KEY_B64
base64 -w0 release-blob.key  # -> RELEASE_BLOB_KEY_B64
# 4. Commit ONLY the .pub files into ci/keys/
```
Never paste private key values into chat, issues or logs.

## Why this matters
A public key fetched next to the artifact proves nothing: an attacker would ship their own.
Here the anchor is pinned in Git, and changes to `ci/keys/` should require review.

## Known limits (Level 2)
- Private keys sit in CI variables: anyone who can run a pipeline on a protected branch can sign. Level 3 moves signing into Vault.
- One key per purpose, no expiry or revocation list yet.
- Verification runs on the CI runner. The Pi pulls by the verified digest but does not re-verify on device.
