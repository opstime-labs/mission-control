#!/usr/bin/env bash
# Verify a release tarball through its SIGNED checksum manifest (the SHA256SUMS pattern).
#   1. the manifest's signature must verify against the pinned public key
#   2. the manifest must name exactly this release file
#   3. the tarball's SHA-256 must equal the hash in the manifest
# Usage: verify-release.sh <tarball> <manifest.sha256> <manifest.sha256.sig> <public-key.pem> [expected_name]
# Exit:  0 = verified, non-zero = refuse to deploy
set -euo pipefail
TARBALL="${1:?usage: verify-release.sh <tarball> <manifest> <manifest.sig> <pubkey> [expected_name]}"
MANIFEST="${2:?missing manifest}"; SIG="${3:?missing signature}"; PUB="${4:?missing public key}"
EXPECTED_NAME="${5:-$(basename "${TARBALL}")}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
[ -s "${TARBALL}" ] || { echo "VERIFY FAILED: missing or empty: ${TARBALL}" >&2; exit 2; }

"${DIR}/verify/verify-blob.sh" "${MANIFEST}" "${SIG}" "${PUB}" >/dev/null \
  || { echo "VERIFY FAILED: checksum manifest signature invalid. Refusing to deploy." >&2; exit 1; }

[ "$(wc -l < "${MANIFEST}")" -eq 1 ] || { echo "VERIFY FAILED: manifest must have exactly one line" >&2; exit 1; }
read -r WANT_HASH NAME < "${MANIFEST}"
NAME="${NAME#\*}"   # sha256sum binary-mode marker
[ "${NAME}" = "${EXPECTED_NAME}" ] \
  || { echo "VERIFY FAILED: manifest is for '${NAME}', expected '${EXPECTED_NAME}'" >&2; exit 1; }

GOT_HASH="$(sha256sum "${TARBALL}" | cut -d' ' -f1)"
[ "${GOT_HASH}" = "${WANT_HASH}" ] \
  || { echo "VERIFY FAILED: ${TARBALL} hash does not match the signed manifest. Refusing to deploy." >&2; exit 1; }
echo "VERIFIED: ${EXPECTED_NAME} sha256=${GOT_HASH:0:16}... via signed manifest (key fingerprint $(openssl pkey -pubin -in "${PUB}" -outform DER | sha256sum | cut -c1-16))"
