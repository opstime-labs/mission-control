#!/usr/bin/env bash
# Verify the SBOM attestations on an image digest against the pinned cosign public key
# (fails closed). Passes only if, for EVERY expected platform, there is a CycloneDX attestation
# signed by that key, for this exact digest, that lists the first-party libsensor_hal.so.
#
#   verify-sbom.sh <registry/repo@sha256:...> <cosign.pub>
#
# Env:   NEXUS_USER, NEXUS_PASS, REGISTRY_HOST      registry login (skipped if unset)
#        SBOM_PLATFORMS   default "linux/amd64 linux/arm64"
#        SBOM_OUT_DIR     if set, the verified SBOMs are written there (for the deploy record)
#        SBOM_REQUIRE_NATIVE  true (default) | false: images without our native lib (builder)
#        COSIGN_RUNNER    docker (default, CI) | local (cosign on PATH; tests)
#        COSIGN_IMAGE     pinned in ci/tool-images.conf
set -euo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/tool-images.sh
. "${SCRIPTS}/lib/tool-images.sh"   # COSIGN_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "${SCRIPTS}/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
REF="${1:?usage: verify-sbom.sh <image@sha256:digest> <cosign.pub>}"
PUB="${2:?missing public key path}"
[[ "${REF}" == *@sha256:* ]] || { echo "Refusing to verify a tag; pass image@sha256:digest" >&2; exit 2; }
[ -s "${PUB}" ] || { echo "SBOM VERIFY FAILED: public key missing: ${PUB}" >&2; exit 2; }
RUNNER="${COSIGN_RUNNER:-docker}"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT INT TERM
cp "${PUB}" "${WORK}/cosign.pub"
export DOCKER_CONFIG="${WORK}/docker"
mkdir -p "${DOCKER_CONFIG}"
if [ -n "${NEXUS_USER:-}" ]; then
  echo "${NEXUS_PASS:?}" | docker login -u "${NEXUS_USER}" --password-stdin "${REGISTRY_HOST:?}" >/dev/null
fi

ARGS=(verify-attestation --key /work/cosign.pub --type cyclonedx
      --insecure-ignore-tlog=true "${REF}")
RC=0
case "${RUNNER}" in
  local)  cosign "${ARGS[@]/\/work/${WORK}}" > "${WORK}/att.jsonl" 2> "${WORK}/err.log" || RC=$? ;;
  docker) docker run --rm --network host -u "$(id -u):$(id -g)" -e DOCKER_CONFIG=/work/docker \
            -v "${WORK}:/work" -w /work "${NEXUS_CA_FLAGS[@]}" "${COSIGN_IMAGE}" "${ARGS[@]}" \
            > "${WORK}/att.jsonl" 2> "${WORK}/err.log" || RC=$? ;;
  *) echo "COSIGN_RUNNER must be docker or local" >&2; exit 2 ;;
esac
if [ "${RC}" -ne 0 ]; then
  sed 's/^/    /' "${WORK}/err.log" >&2
  echo "SBOM VERIFY FAILED: ${REF} has no CycloneDX attestation from the pinned key. Refusing to deploy." >&2
  exit 1
fi

# cosign checked the signatures and the digest; now check what was signed.
read -r -a PLATFORMS <<< "${SBOM_PLATFORMS:-linux/amd64 linux/arm64}"
REQUIRE_NATIVE="${SBOM_REQUIRE_NATIVE:-true}" \
python3 -I "${SCRIPTS}/lib/sbom_check_attestations.py" "${WORK}/att.jsonl" "${REF#*@}" \
  "${SBOM_OUT_DIR:-}" "${PLATFORMS[@]}"
echo "SBOM VERIFIED: ${REF}"
