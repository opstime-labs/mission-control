#!/usr/bin/env bash
# Verify an image signature BY DIGEST against the pinned cosign public key.
# Usage: verify-image.sh <registry/repo@sha256:...> <cosign.pub>
# Env:   NEXUS_USER, NEXUS_PASS, REGISTRY_HOST, COSIGN_IMAGE
set -euo pipefail
# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # COSIGN_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
REF="${1:?usage: verify-image.sh <image@sha256:digest> <cosign.pub>}"
PUB="${2:?missing public key path}"
[[ "${REF}" == *@sha256:* ]] || { echo "Refusing to verify a tag; pass image@sha256:digest" >&2; exit 2; }
[ -s "${PUB}" ] || { echo "VERIFY FAILED: public key missing: ${PUB}" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT INT TERM
cp "${PUB}" "${WORK}/cosign.pub"
export DOCKER_CONFIG="${WORK}/docker"
mkdir -p "${DOCKER_CONFIG}"
echo "${NEXUS_PASS}" | docker login -u "${NEXUS_USER}" --password-stdin "${REGISTRY_HOST}" >/dev/null

# --insecure-ignore-tlog: nothing was uploaded to a transparency log at signing time.
if docker run --rm --network host \
    -u "$(id -u):$(id -g)" \
    -e DOCKER_CONFIG=/work/docker \
    -v "${WORK}:/work" -w /work "${NEXUS_CA_FLAGS[@]}" \
    "${COSIGN_IMAGE}" verify \
      --key /work/cosign.pub \
      --insecure-ignore-tlog=true \
      "${REF}" > "${WORK}/verify.json"; then
  echo "VERIFIED: ${REF}"
else
  echo "VERIFY FAILED: ${REF} has no valid signature from the pinned key. Refusing to deploy." >&2
  exit 1
fi
