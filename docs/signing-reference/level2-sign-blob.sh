#!/usr/bin/env bash
# REFERENCE ONLY, NOT USED BY THE PIPELINE. Level 2 tarball signing (key in a CI variable),
# replaced by Vault transit in PR 50. Kept to show the evolution; the CI variable is deleted.
# Runnable locally for a lab: RELEASE_BLOB_KEY_B64=$(base64 -w0 my-test.key) ./level2-sign-blob.sh file
#
# Sign a release file with an Ed25519 private key (Level 1 method, as it ran in CI).
# Usage: sign-blob.sh <file>
# Env:   RELEASE_BLOB_KEY_B64  base64 of the PEM private key (protected + masked CI variable)
# Out:   <file>.sig  (raw Ed25519 signature)
set -euo pipefail
FILE="${1:?usage: sign-blob.sh <file>}"
: "${RELEASE_BLOB_KEY_B64:?RELEASE_BLOB_KEY_B64 is not set (protected variable missing or branch not protected)}"

KEY_TMP="$(mktemp)"
chmod 600 "${KEY_TMP}"
trap 'shred -u -z "${KEY_TMP}" 2>/dev/null || rm -f "${KEY_TMP}"' EXIT INT TERM
printf '%s' "${RELEASE_BLOB_KEY_B64}" | base64 -d > "${KEY_TMP}"

openssl pkeyutl -sign -inkey "${KEY_TMP}" -rawin -in "${FILE}" -out "${FILE}.sig"
echo "Signed ${FILE} -> ${FILE}.sig"
