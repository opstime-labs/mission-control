#!/usr/bin/env bash
# Verify the raw release's SIGNED provenance and the SBOM it binds (MCO-55). Fails closed.
#   1. the provenance signature verifies against the pinned release-blob public key
#   2. its subject = this release file name + this tarball's SHA-256
#   3. its SBOM byproduct SHA-256 = this SBOM file; the SBOM is CycloneDX and lists sensor_hal
#   4. it records the git commit and the builder image digest
# Run AFTER verify-release.sh (which checks the tarball against the signed checksum manifest).
# Usage: verify-release-provenance.sh <tarball> <sbom.cdx.json> <provenance.json> <provenance.json.sig> <pubkey> [expected_name]
set -euo pipefail
TARBALL="${1:?usage: verify-release-provenance.sh <tarball> <sbom> <provenance> <provenance.sig> <pubkey> [expected_name]}"
SBOM="${2:?missing SBOM}"; PROV="${3:?missing provenance}"; SIG="${4:?missing signature}"; PUB="${5:?missing public key}"
EXPECTED_NAME="${6:-$(basename "${TARBALL}")}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
for f in "${TARBALL}" "${SBOM}"; do [ -s "$f" ] || { echo "PROVENANCE VERIFY FAILED: missing or empty: $f" >&2; exit 2; }; done
"${DIR}/verify/verify-blob.sh" "${PROV}" "${SIG}" "${PUB}" >/dev/null \
  || { echo "PROVENANCE VERIFY FAILED: provenance signature invalid. Refusing to deploy." >&2; exit 1; }
python3 -I "${DIR}/lib/check_provenance.py" "${PROV}" "${TARBALL}" "${SBOM}" "${EXPECTED_NAME}"
