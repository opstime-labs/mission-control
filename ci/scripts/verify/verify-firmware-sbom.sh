#!/usr/bin/env bash
# Verify a firmware image AND its SBOM (MCO-90). The signature comes first: the header it covers names the
# SBOM by SHA-256, so the SBOM needs no signature of its own. Then compare the SBOM with what is in the image.
# Usage: verify-firmware-sbom.sh <image> <sbom.cdx.json> <public key or root certificate>

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate arguments & confirm the SBOM file exists
#    Note: PUB holds either a legacy public key or an X.509 root certificate.
# ------------------------------------------------------------------------------
IMAGE="${1:?usage: verify-firmware-sbom.sh <image> <sbom> <trust anchor>}"; SBOM="${2:?missing SBOM}"; PUB="${3:?missing trust anchor}"
S="$(cd "$(dirname "$0")/.." && pwd)"
[ -s "${SBOM}" ] || { echo "FIRMWARE SBOM REFUSED: no SBOM at ${SBOM}" >&2; exit 1; }

# ------------------------------------------------------------------------------
# 2. Verify the image signature first (establishes trust in the header)
# ------------------------------------------------------------------------------
"${S}/verify/verify-firmware.sh" "${IMAGE}" "${PUB}"

# ------------------------------------------------------------------------------
# 3. Verify the SBOM matches the signed header & payload contents
#    python3 -I runs in isolated mode to ignore untrusted env/site paths.
# ------------------------------------------------------------------------------
python3 -I "${S}/lib/firmware_sbom.py" check "${IMAGE}" "${SBOM}"