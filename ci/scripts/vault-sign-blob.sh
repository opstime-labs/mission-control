#!/usr/bin/env bash
# Sign a release file with an Ed25519 key that lives INSIDE Vault (transit engine).
# The private key never leaves Vault: we send the file, Vault returns a signature.
# Usage: vault-sign-blob.sh <file>
# Env:   VAULT_ADDR   e.g. https://vault.homelab.local:8200
#        VAULT_TOKEN  short-lived token allowed to call transit/sign/<key> only
#        TRANSIT_MOUNT (default: transit)   TRANSIT_KEY (default: release-blob)
# Out:   <file>.sig  raw 64-byte Ed25519 signature, same format as sign-blob.sh,
#        so verify-blob.sh and the pinned ci/keys/release-blob.pub check it unchanged.
set -euo pipefail
FILE="${1:?usage: vault-sign-blob.sh <file>}"
: "${VAULT_ADDR:?VAULT_ADDR is not set}"
: "${VAULT_TOKEN:?VAULT_TOKEN is not set (log in to Vault first)}"
MOUNT="${TRANSIT_MOUNT:-transit}"
KEY="${TRANSIT_KEY:-release-blob}"
[ -s "${FILE}" ] || { echo "Nothing to sign: ${FILE} missing or empty" >&2; exit 2; }

WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT INT TERM
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")   # pinned homelab CA

# Token goes in a 600 header file, never on the command line (ps / /proc leak).
printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" > "${WORK}/hdr"
# Ed25519 signs the whole message (pure Ed25519; Ed25519ph is Vault Enterprise only),
# so the file itself is sent, base64-encoded. Vault rejects any JSON string over 1 MiB
# (listener max_json_string_value_length), so sign a checksum manifest, not a tarball.
MAX=700000   # bytes before base64 (+33%) stays under 1 MiB
[ "$(stat -c %s "${FILE}")" -le "${MAX}" ] || { echo "Refusing: ${FILE} is over ${MAX} bytes. Sign its .sha256 manifest instead." >&2; exit 2; }
{ printf '{"input":"'; base64 -w0 "${FILE}"; printf '"}'; } > "${WORK}/body.json"

HTTP=$(curl -sS "${CA_ARGS[@]}" -o "${WORK}/resp.json" -w '%{http_code}' \
  -H @"${WORK}/hdr" -H 'Content-Type: application/json' \
  -X POST --data @"${WORK}/body.json" \
  "${VAULT_ADDR%/}/v1/${MOUNT}/sign/${KEY}")
if [ "${HTTP}" != "200" ]; then
  echo "Vault refused to sign (HTTP ${HTTP}):" >&2
  grep -o '"errors":\[[^]]*\]' "${WORK}/resp.json" >&2 || true
  exit 1
fi

# Response: {"data":{"signature":"vault:v<N>:<base64>","key_version":N}}
SIG_FIELD=$(grep -o '"signature":"vault:v[0-9]*:[A-Za-z0-9+/=]*"' "${WORK}/resp.json" | cut -d'"' -f4)
[ -n "${SIG_FIELD}" ] || { echo "No signature in Vault response" >&2; exit 1; }
KEY_VERSION=$(printf '%s' "${SIG_FIELD}" | cut -d: -f2)
printf '%s' "${SIG_FIELD##*:}" | base64 -d > "${FILE}.sig"
[ "$(stat -c %s "${FILE}.sig")" = "64" ] || { echo "Unexpected signature length" >&2; exit 1; }
echo "Signed ${FILE} -> ${FILE}.sig (Vault ${MOUNT}/${KEY} ${KEY_VERSION})"
