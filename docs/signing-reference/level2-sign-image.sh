#!/usr/bin/env bash
# REFERENCE ONLY, NOT USED BY THE PIPELINE. Level 2 image signing (cosign key in CI variables),
# replaced by cosign hashivault://cosign (key in Vault) in Level 3 step 4.
#
# Sign a pushed image BY DIGEST with cosign (key-based, no public transparency log).
# Usage: sign-image.sh <registry/repo@sha256:...>
# Env:   COSIGN_PRIVATE_KEY_B64 (base64 of cosign.key), COSIGN_PASSWORD,
#        NEXUS_USER, NEXUS_PASS, REGISTRY_HOST, COSIGN_IMAGE
set -euo pipefail
REF="${1:?usage: sign-image.sh <image@sha256:digest>}"
[[ "${REF}" == *@sha256:* ]] || { echo "Refusing to sign a tag; pass image@sha256:digest" >&2; exit 2; }
: "${COSIGN_PRIVATE_KEY_B64:?missing}" "${COSIGN_PASSWORD:?missing}" "${COSIGN_IMAGE:?missing}"

WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'shred -u -z "${WORK}/cosign.key" 2>/dev/null; rm -rf "${WORK}"' EXIT INT TERM
printf '%s' "${COSIGN_PRIVATE_KEY_B64}" | base64 -d > "${WORK}/cosign.key"
chmod 600 "${WORK}/cosign.key"   # cosign container runs as the same uid

# Registry login into a throwaway docker config, mounted into the cosign container
export DOCKER_CONFIG="${WORK}/docker"
mkdir -p "${DOCKER_CONFIG}"
echo "${NEXUS_PASS}" | docker login -u "${NEXUS_USER}" --password-stdin "${REGISTRY_HOST}" >/dev/null

COSIGN() {
  docker run --rm --network host \
    -u "$(id -u):$(id -g)" \
    -e COSIGN_PASSWORD \
    -e DOCKER_CONFIG=/work/docker \
    -v "${WORK}:/work" -w /work \
    "${COSIGN_IMAGE}" "$@"
}

# Empty signing config = no Rekor / TSA upload (homelab, private registry).
COSIGN signing-config create --out /work/signing-config.json
COSIGN sign --yes --key /work/cosign.key \
  --signing-config /work/signing-config.json \
  --allow-http-registry \
  "${REF}"
echo "Signed ${REF}"
