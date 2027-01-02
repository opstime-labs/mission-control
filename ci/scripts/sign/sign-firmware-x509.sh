#!/usr/bin/env bash
# Sign the firmware header with a key made for this one build and a 10-minute certificate from Vault (MCO-97).
#   1. create a P-256 key in memory   2. Vault turns its request into a certificate   3. sign, delete the key
#   4. get a trusted timestamp from DigiCert TSA over the signature: the certificate expires long before most installs, so the
#      device needs proof of WHEN it was signed
#   5. pack the image and check it with the script the Pi uses
# The private key never leaves this job; Vault only sees the request. The timestamp server sees only a hash.
# Usage: sign-firmware-x509.sh <name>.header      (<name>.payload next to it)
# Env:   VAULT_ADDR VAULT_TOKEN [VAULT_CACERT]    token of the role mission-control-firmware
#        FIRMWARE_ROOT_CERT      default ci/keys/firmware-root.crt
#        FIRMWARE_TSA_URL        default http://timestamp.digicert.com (plain HTTP is normal: the answer is signed)
#        FIRMWARE_TSA_ROOT       default ci/keys/timestamp-root.crt
#        FIRMWARE_CERT_TTL       default 10m; the Vault role caps it

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate arguments, environment & input files
# ------------------------------------------------------------------------------
HEADER="${1:?usage: sign-firmware-x509.sh <name>.header}"
BASE="${HEADER%.header}"
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
ROOT_CERT="${FIRMWARE_ROOT_CERT:-ci/keys/firmware-root.crt}"
export FIRMWARE_TSA_ROOT="${FIRMWARE_TSA_ROOT:-ci/keys/timestamp-root.crt}"
S="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/firmware-x509.sh
. "${S}/lib/firmware-x509.sh"

[ "$(stat -c %s "${HEADER}")" = 1024 ] || { echo "Header must be exactly 1024 bytes: ${HEADER}" >&2; exit 2; }
[ -s "${BASE}.payload" ] || { echo "Missing payload: ${BASE}.payload" >&2; exit 2; }

# ------------------------------------------------------------------------------
# 2. Generate ephemeral P-256 key & CSR in RAM (/dev/shm, never on disk)
#    build.key: ECDSA NIST P-256 private key (0600); public key is derived from it.
#    build.csr: Embeds the derived public key + identity metadata CN=mission-control-firmware,
#               self-signed with build.key so Vault can verify proof of possession (ownership).
# ------------------------------------------------------------------------------
umask 077
WORK="$(mktemp -d /dev/shm/fw-sign.XXXXXX)"; trap 'rm -rf "${WORK}"' EXIT INT TERM   # memory, never the disk
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${WORK}/build.key" 2>/dev/null
openssl req -new -key "${WORK}/build.key" -subj "/CN=mission-control-firmware" -out "${WORK}/build.csr"

# -------------------------------------------------------------------------------------------------
# 3. Request a 10-minute X.509 certificate (leaf.crt) from Vault PKI (token kept off argv)
#    Vault processes the CSR in three steps:
#      1. Verifies public key ownership (proof-of-possession) via the CSR signature.
#      2. Builds `leaf.crt` (10m TTL) embedding the verified public key and identity metadata.
#      3. Signs `leaf.crt` with its Intermediate CA private key and returns it along with `int.crt`.
#    Both certs are bundled into the image so the Pi (pinning only `firmware-root.crt`)
#    can verify the chain offline: Root CA -> int.crt -> leaf.crt -> 1024B header signature.
# ----------------------------------------------------------------------------------------------
printf 'X-Vault-Token: %s\n' "${VAULT_TOKEN}" > "${WORK}/hdr"   # not on argv
printf '{"common_name":"mission-control-firmware","exclude_cn_from_sans":true,"ttl":"%s","csr":"%s"}' \
  "${FIRMWARE_CERT_TTL:-10m}" "$(awk '{printf "%s\\n", $0}' "${WORK}/build.csr")" > "${WORK}/body.json"
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")
HTTP=$(curl -sS "${CA_ARGS[@]}" -o "${WORK}/resp.json" -w '%{http_code}' -H @"${WORK}/hdr" \
  -H 'Content-Type: application/json' --data @"${WORK}/body.json" "${VAULT_ADDR%/}/v1/pki-firmware/sign/firmware-release")
if [ "${HTTP}" != 200 ]; then
  echo "Vault refused the certificate (HTTP ${HTTP}):" >&2
  grep -o '"errors":\[[^]]*\]' "${WORK}/resp.json" >&2 || true
  exit 1
fi
python3 -I -c 'import json, sys
data = json.load(open(sys.argv[1]))["data"]
for key, path in (("certificate", sys.argv[2]), ("issuing_ca", sys.argv[3])):
    open(path, "w").write(data[key] + "\n")' "${WORK}/resp.json" "${WORK}/leaf.crt" "${WORK}/int.crt"
openssl x509 -in "${WORK}/leaf.crt" -outform DER -out "${WORK}/leaf.der"
openssl x509 -in "${WORK}/int.crt" -outform DER -out "${WORK}/int.der"

# ------------------------------------------------------------------------------
# 4. Sign the 1024-byte header, then immediately delete the private key
# ------------------------------------------------------------------------------
openssl dgst -sha256 -sign "${WORK}/build.key" -out "${WORK}/sig" "${HEADER}"
rm -f "${WORK}/build.key"
echo "Signed with a build key, now deleted. Certificate $(openssl x509 -in "${WORK}/leaf.crt" -noout -serial -enddate | tr '\n' ' ')"

# ------------------------------------------------------------------------------
# 5. Request & verify RFC 3161 trusted timestamp over the signature hash
#    DigiCert's public TSA only sees the SHA-256 hash of the signature (never the
#    firmware). Plain HTTP is safe because the response is signed and verified
#    against FIRMWARE_TSA_ROOT below (including nonce check to prevent replay).
# ------------------------------------------------------------------------------
openssl ts -query -data "${WORK}/sig" -sha256 -cert -out "${WORK}/ts.req" 2>/dev/null
curl -sS -f --retry 3 --retry-all-errors --max-time 30 -H 'Content-Type: application/timestamp-query' \
  --data-binary @"${WORK}/ts.req" -o "${WORK}/ts.resp" "${FIRMWARE_TSA_URL:-http://timestamp.digicert.com}" \
  || { echo "No timestamp from ${FIRMWARE_TSA_URL:-http://timestamp.digicert.com}. Nothing was signed off; run the job again." >&2; exit 1; }
# Against our own request: also proves the answer is for this request (nonce) and not an old one
openssl ts -verify -queryfile "${WORK}/ts.req" -in "${WORK}/ts.resp" -CAfile "${FIRMWARE_TSA_ROOT}" >/dev/null 2>&1 \
  || { echo "The timestamp does not verify against ${FIRMWARE_TSA_ROOT}" >&2; exit 1; }

# ------------------------------------------------------------------------------
# 6. Pack final image & verify against the root certificate
# ------------------------------------------------------------------------------
umask 022
fw2_pack "${WORK}/sig" "${WORK}/leaf.der" "${WORK}/int.der" "${WORK}/ts.resp" "${HEADER}" "${BASE}.payload" "${BASE}.img"
"${S}/verify/verify-firmware.sh" "${BASE}.img" "${ROOT_CERT}"