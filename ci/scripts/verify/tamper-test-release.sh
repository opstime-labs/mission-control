#!/usr/bin/env bash
# Negative tests for verify-release.sh. Each tampered input MUST be refused:
#   a) one byte flipped in the tarball         (hash no longer matches the signed manifest)
#   b) attacker rewrites the manifest's hash   (manifest signature no longer verifies)
#   c) valid signed manifest of ANOTHER file   (name binding)
# Usage: tamper-test-release.sh <tarball> <manifest> <manifest.sig> <pubkey> [expected_name]
set -euo pipefail
TARBALL="${1:?}"; MANIFEST="${2:?}"; SIG="${3:?}"; PUB="${4:?}"; NAME="${5:-$(basename "${TARBALL}")}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

must_refuse() {  # must_refuse <label> <tarball> <manifest> <expected_name>
  if "${DIR}/verify/verify-release.sh" "$2" "$3" "${SIG}" "${PUB}" "$4" >/dev/null 2>&1; then
    echo "TAMPER TEST FAILED (${1}): tampered input was accepted" >&2; exit 1
  fi
  echo "TAMPER TEST PASSED (${1}): refused"
}

cp "${TARBALL}" "${WORK}/t.tar.gz"
BYTE=$(od -An -tu1 -N1 "${TARBALL}" | tr -d ' ')
printf '%b' "\\0$(printf '%03o' $(( BYTE ^ 255 )))" | dd of="${WORK}/t.tar.gz" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null
cmp -s "${TARBALL}" "${WORK}/t.tar.gz" && { echo "TAMPER TEST BROKEN: copy not modified" >&2; exit 2; }
must_refuse "tarball modified" "${WORK}/t.tar.gz" "${MANIFEST}" "${NAME}"

printf '%s  %s\n' "$(sha256sum "${WORK}/t.tar.gz" | cut -d' ' -f1)" "${NAME}" > "${WORK}/forged.sha256"
must_refuse "manifest rewritten" "${WORK}/t.tar.gz" "${WORK}/forged.sha256" "${NAME}"

must_refuse "wrong file name" "${TARBALL}" "${MANIFEST}" "other-release.tar.gz"
