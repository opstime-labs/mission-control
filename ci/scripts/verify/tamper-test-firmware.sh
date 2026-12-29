#!/usr/bin/env bash
# Negative tests: every changed copy of a valid firmware image or its SBOM MUST be refused, for the expected reason.
# Usage: tamper-test-firmware.sh <image> <sbom.cdx.json> <public key or root certificate>

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate inputs, detect image format & verify the unmodified baseline
# ------------------------------------------------------------------------------
IMAGE="${1:?usage: tamper-test-firmware.sh <image> <sbom> <trust anchor>}"; SBOM="${2:?missing SBOM}"; ANCHOR="${3:?missing trust anchor}"
S="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/firmware-x509.sh
. "${S}/lib/firmware-x509.sh"

# Bytes before the 1024-byte header: 25600 for X.509 (fw2), 64 for legacy Ed25519
if is_fw2 "${IMAGE}"; then FRONT="${FW2_BLOCK}"; else FRONT=64; fi
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

"${S}/verify/verify-firmware-sbom.sh" "${IMAGE}" "${SBOM}" "${ANCHOR}" >/dev/null \
  || { echo "TAMPER TEST BROKEN: the original does not verify" >&2; exit 2; }

# ------------------------------------------------------------------------------
# 2. Test helpers
# ------------------------------------------------------------------------------
must_refuse() {   # must_refuse <label> <file> <expected reason>
  local out
  cmp -s "${IMAGE}" "$2" && { echo "TAMPER TEST BROKEN ($1): copy was not modified" >&2; exit 2; }
  if out="$("${S}/verify/verify-firmware.sh" "$2" "${ANCHOR}" 2>&1)"; then echo "TAMPER TEST FAILED ($1): accepted" >&2; exit 1; fi
  case "${out}" in
    *"$3"*) echo "TAMPER TEST PASSED ($1): ${out}" ;;
    *)      echo "TAMPER TEST FAILED ($1): refused for another reason: ${out}" >&2; exit 1 ;;
  esac
}

# Bitwise-invert the final byte of a file (b ^ 255)
flip_last_byte() {
  local b; b=$(tail -c1 "$1" | od -An -tu1 | tr -d ' ')
  truncate -s -1 "$1"; printf '%b' "\\0$(printf '%03o' $((b ^ 255)))" >> "$1"
}

# ------------------------------------------------------------------------------
# 3. Common image tamper tests (payload, header, trailing data, truncation)
# ------------------------------------------------------------------------------
cp "${IMAGE}" "${WORK}/payload"; flip_last_byte "${WORK}/payload"
must_refuse "payload changed" "${WORK}/payload" "payload hash"

sed 's/^security_version=/security_version=9/' "${IMAGE}" > "${WORK}/header"
must_refuse "header changed" "${WORK}/header" "signature is not valid"

{ cat "${IMAGE}"; echo extra; } > "${WORK}/extra"
must_refuse "data added" "${WORK}/extra" "file size"

head -c $((FRONT + 1936)) "${IMAGE}" > "${WORK}/short"
must_refuse "image cut short" "${WORK}/short" "file size"

# ------------------------------------------------------------------------------
# 4. Format-specific signature, certificate & timestamp tamper tests
# ------------------------------------------------------------------------------
tail -c +$((FRONT + 1)) "${IMAGE}" > "${WORK}/unsigned"; head -c 1024 "${WORK}/unsigned" > "${WORK}/h"

if [ "${FRONT}" = 64 ]; then
  openssl genpkey -algorithm ed25519 -out "${WORK}/other.key"
  openssl pkeyutl -sign -inkey "${WORK}/other.key" -rawin -in "${WORK}/h" -out "${WORK}/s"
  cat "${WORK}/s" "${WORK}/unsigned" > "${WORK}/otherkey"
  must_refuse "signed by another key" "${WORK}/otherkey" "signature is not valid"
else
  # The attacker makes a certificate with our signer's name, but can't get it signed by our CA.
  slot() { tail -c +$(($1 + 1)) "${IMAGE}" | head -c "$2" > "${WORK}/slot" || true   # slot <offset> <size> <out>
           tail -c +9 "${WORK}/slot" | head -c "$((10#$(head -c 8 "${WORK}/slot")))" > "$3" || true; }
  slot 512 512 "${WORK}/sig"; slot 1024 4096 "${WORK}/leaf"; slot 5120 4096 "${WORK}/int"; slot 9216 16384 "${WORK}/ts"
  tail -c +1025 "${WORK}/unsigned" > "${WORK}/p"

  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "${WORK}/other.key" -days 1 \
    -subj "/CN=mission-control-firmware" -addext "extendedKeyUsage=codeSigning" -outform DER -out "${WORK}/other.der" 2>/dev/null
  openssl dgst -sha256 -sign "${WORK}/other.key" -out "${WORK}/s" "${WORK}/h"

  fw2_pack "${WORK}/sig" "${WORK}/other.der" "${WORK}/int" "${WORK}/ts" "${WORK}/h" "${WORK}/p" "${WORK}/selfmade"
  must_refuse "self-made certificate" "${WORK}/selfmade" "certificate chain is not valid"

  fw2_pack "${WORK}/s" "${WORK}/other.der" "${WORK}/int" "${WORK}/ts" "${WORK}/h" "${WORK}/p" "${WORK}/otherkey"
  must_refuse "signed by another key" "${WORK}/otherkey" "timestamp is not valid for this signature"

  fw2_pack "${WORK}/sig" "${WORK}/leaf" "${WORK}/int" "${WORK}/h" "${WORK}/h" "${WORK}/p" "${WORK}/notime"
  must_refuse "no timestamp" "${WORK}/notime" "timestamp is unreadable"
fi

# ------------------------------------------------------------------------------
# 5. SBOM tamper test (hide a library from the SBOM reader)
# ------------------------------------------------------------------------------
sed 's/"cJSON"/"other"/' "${SBOM}" > "${WORK}/sbom"
cmp -s "${SBOM}" "${WORK}/sbom" && { echo "TAMPER TEST BROKEN (SBOM changed): copy was not modified" >&2; exit 2; }
if out="$("${S}/verify/verify-firmware-sbom.sh" "${IMAGE}" "${WORK}/sbom" "${ANCHOR}" 2>&1)"; then
  echo "TAMPER TEST FAILED (SBOM changed): accepted" >&2; exit 1
fi
case "${out}" in
  *"SBOM hash does not match the signed header"*) echo "TAMPER TEST PASSED (SBOM changed): ${out##*$'\n'}" ;;
  *) echo "TAMPER TEST FAILED (SBOM changed): refused for another reason: ${out}" >&2; exit 1 ;;
esac