#!/usr/bin/env bash
# Sign the firmware header in Vault and assemble the image (MCO-80):
#   <name>.img = 64-byte Ed25519 signature | 1024-byte header | payload
# The header holds the payload's size and SHA-256, so one small signature covers the whole image.
# Then check the result with the same script the Pi uses, against the public key pinned in Git.
# Usage: sign-firmware.sh <name>.header      (<name>.payload next to it)
# Env:   VAULT_ADDR VAULT_TOKEN [VAULT_CACERT]   token allowed to sign with transit key "firmware" only
#        FIRMWARE_PUBLIC_KEY                     default ci/keys/firmware.pub

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate arguments & input files
# ------------------------------------------------------------------------------
HEADER="${1:?usage: sign-firmware.sh <name>.header}"
BASE="${HEADER%.header}"
PUB="${FIRMWARE_PUBLIC_KEY:-ci/keys/firmware.pub}"
S="$(cd "$(dirname "$0")/.." && pwd)"

[ "$(stat -c %s "${HEADER}")" = 1024 ] || { echo "Header must be exactly 1024 bytes: ${HEADER}" >&2; exit 2; }
[ -s "${BASE}.payload" ] || { echo "Missing payload: ${BASE}.payload" >&2; exit 2; }

# ------------------------------------------------------------------------------
# 2. Sign header in Vault (Ed25519 transit key "firmware")
# ------------------------------------------------------------------------------
TRANSIT_KEY=firmware "${S}/sign/vault-sign-blob.sh" "${HEADER}"

# ------------------------------------------------------------------------------
# 3. Assemble final image (sig | header | payload in to ${BASE}.img) & Verify the 
# result with the same script the Pi uses, against the public key pinned in Git.
# ------------------------------------------------------------------------------
cat "${HEADER}.sig" "${HEADER}" "${BASE}.payload" > "${BASE}.img"
rm -f "${HEADER}.sig"
"${S}/verify/verify-firmware.sh" "${BASE}.img" "${PUB}"