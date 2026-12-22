#!/usr/bin/env bash
# Negative test: a one-byte change to a signed file MUST fail verification.
# Usage: tamper-test-blob.sh <file> <file.sig> <public-key.pem>
set -euo pipefail
FILE="${1:?}"; SIG="${2:?}"; PUB="${3:?}"
DIR="$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
cp "${FILE}" "${WORK}/tampered"
# flip the first byte
BYTE=$(od -An -tu1 -N1 "${FILE}" | tr -d ' ')
printf '%b' "\\0$(printf '%03o' $(( BYTE ^ 255 )))" | dd of="${WORK}/tampered" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null

cmp -s "${FILE}" "${WORK}/tampered" && { echo "TAMPER TEST BROKEN: copy was not modified" >&2; exit 2; }

if "${DIR}/verify/verify-blob.sh" "${WORK}/tampered" "${SIG}" "${PUB}" >/dev/null 2>&1; then
  echo "TAMPER TEST FAILED: modified file was accepted" >&2
  exit 1
fi
echo "TAMPER TEST PASSED: modified file was refused"
