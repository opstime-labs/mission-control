#!/usr/bin/env bash
# Negative tests: every changed copy of a valid firmware image or its SBOM MUST be refused, for the expected reason.
# Usage: tamper-test-firmware.sh <image> <sbom.cdx.json> <public-key.pem>
set -euo pipefail
IMAGE="${1:?usage: tamper-test-firmware.sh <image> <sbom> <pubkey>}"; SBOM="${2:?missing SBOM}"; PUB="${3:?missing public key}"
S="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
"${S}/verify/verify-firmware-sbom.sh" "${IMAGE}" "${SBOM}" "${PUB}" >/dev/null || { echo "TAMPER TEST BROKEN: the original does not verify" >&2; exit 2; }

must_refuse() {   # must_refuse <label> <file> <expected reason>
  local out
  cmp -s "${IMAGE}" "$2" && { echo "TAMPER TEST BROKEN ($1): copy was not modified" >&2; exit 2; }
  if out="$("${S}/verify/verify-firmware.sh" "$2" "${PUB}" 2>&1)"; then echo "TAMPER TEST FAILED ($1): accepted" >&2; exit 1; fi
  case "${out}" in *"$3"*) echo "TAMPER TEST PASSED ($1): ${out}" ;;
    *) echo "TAMPER TEST FAILED ($1): refused for another reason: ${out}" >&2; exit 1 ;; esac
}
flip_last_byte() { local b; b=$(tail -c1 "$1" | od -An -tu1 | tr -d ' ')
  truncate -s -1 "$1"; printf '%b' "\\0$(printf '%03o' $((b ^ 255)))" >> "$1"; }

cp "${IMAGE}" "${WORK}/payload"; flip_last_byte "${WORK}/payload"
must_refuse "payload changed" "${WORK}/payload" "payload hash"
sed 's/^security_version=/security_version=9/' "${IMAGE}" > "${WORK}/header"
must_refuse "header changed" "${WORK}/header" "signature is not valid"
{ cat "${IMAGE}"; echo extra; } > "${WORK}/extra"
must_refuse "data added" "${WORK}/extra" "file size"
head -c 2000 "${IMAGE}" > "${WORK}/short"
must_refuse "image cut short" "${WORK}/short" "file size"
openssl genpkey -algorithm ed25519 -out "${WORK}/other.key"
tail -c +65 "${IMAGE}" > "${WORK}/unsigned"; head -c 1024 "${WORK}/unsigned" > "${WORK}/h"
openssl pkeyutl -sign -inkey "${WORK}/other.key" -rawin -in "${WORK}/h" -out "${WORK}/s"
cat "${WORK}/s" "${WORK}/unsigned" > "${WORK}/otherkey"
must_refuse "signed by another key" "${WORK}/otherkey" "signature is not valid"

sed 's/"cJSON"/"other"/' "${SBOM}" > "${WORK}/sbom"   # hide a library from the reader of the SBOM
cmp -s "${SBOM}" "${WORK}/sbom" && { echo "TAMPER TEST BROKEN (SBOM changed): copy was not modified" >&2; exit 2; }
if out="$("${S}/verify/verify-firmware-sbom.sh" "${IMAGE}" "${WORK}/sbom" "${PUB}" 2>&1)"; then
  echo "TAMPER TEST FAILED (SBOM changed): accepted" >&2; exit 1; fi
case "${out}" in *"SBOM hash does not match the signed header"*) echo "TAMPER TEST PASSED (SBOM changed): ${out##*$'\n'}" ;;
  *) echo "TAMPER TEST FAILED (SBOM changed): refused for another reason: ${out}" >&2; exit 1 ;; esac
