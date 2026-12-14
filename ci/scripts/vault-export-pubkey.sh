#!/usr/bin/env bash
# Export the PUBLIC half of a Vault transit Ed25519 key as a PEM file for ci/keys/.
# Run once on a workstation after creating or rotating the key; review and commit the .pem.
# Usage: vault-export-pubkey.sh <out.pem> [key_version]
# Env:   VAULT_ADDR, VAULT_TOKEN (needs read on <mount>/keys/<key>), TRANSIT_MOUNT, TRANSIT_KEY
set -euo pipefail
OUT="${1:?usage: vault-export-pubkey.sh <out.pem> [key_version]}"
VERSION="${2:-}"
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
MOUNT="${TRANSIT_MOUNT:-transit}"
KEY="${TRANSIT_KEY:-release-blob}"

WORK="$(mktemp -d)"; chmod 700 "${WORK}"; trap 'rm -rf "${WORK}"' EXIT INT TERM
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")   # pinned homelab CA
printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" > "${WORK}/hdr"
curl -sS "${CA_ARGS[@]}" -f -H @"${WORK}/hdr" "${VAULT_ADDR%/}/v1/${MOUNT}/keys/${KEY}" > "${WORK}/key.json"

grep -q '"type":"ed25519"' "${WORK}/key.json" || { echo "${MOUNT}/${KEY} is not an ed25519 key" >&2; exit 1; }
[ -n "${VERSION}" ] || VERSION=$(grep -o '"latest_version":[0-9]*' "${WORK}/key.json" | cut -d: -f2)
# For ed25519, Vault returns the raw 32-byte public key, base64-encoded.
RAW_B64=$(tr -d '\n' < "${WORK}/key.json" | grep -o "\"${VERSION}\":{[^}]*}" | grep -o '"public_key":"[^"]*"' | cut -d'"' -f4)
[ -n "${RAW_B64}" ] || { echo "No public key for version ${VERSION}" >&2; exit 1; }
printf '%s' "${RAW_B64}" | base64 -d > "${WORK}/raw"
[ "$(stat -c %s "${WORK}/raw")" = "32" ] || { echo "Unexpected public key length" >&2; exit 1; }

# Wrap the raw key in the standard SubjectPublicKeyInfo header for Ed25519
# (OID 1.3.101.112), then let openssl write the PEM.
{ printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; cat "${WORK}/raw"; } > "${WORK}/spki.der"
openssl pkey -pubin -inform DER -in "${WORK}/spki.der" -out "${OUT}"
echo "Wrote ${OUT} (${MOUNT}/${KEY} v${VERSION}, fingerprint $(openssl pkey -pubin -in "${OUT}" -outform DER | sha256sum | cut -c1-16))"
