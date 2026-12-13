#!/usr/bin/env bash
# Verify a release file against its signature with a pinned public key.
# Usage: verify-blob.sh <file> <file.sig> <public-key.pem>
# Exit:  0 = verified, non-zero = refuse to deploy
set -euo pipefail
FILE="${1:?usage: verify-blob.sh <file> <sig> <pubkey>}"
SIG="${2:?missing signature path}"
PUB="${3:?missing public key path}"
for f in "${FILE}" "${SIG}" "${PUB}"; do
  [ -s "$f" ] || { echo "VERIFY FAILED: missing or empty: $f" >&2; exit 2; }
done

if openssl pkeyutl -verify -pubin -inkey "${PUB}" -rawin -in "${FILE}" -sigfile "${SIG}"; then
  echo "VERIFIED: ${FILE} (key fingerprint $(openssl pkey -pubin -in "${PUB}" -outform DER | sha256sum | cut -c1-16))"
else
  echo "VERIFY FAILED: ${FILE} does not match its signature. Refusing to deploy." >&2
  exit 1
fi
