#!/usr/bin/env bash
# Scan a PUSHED image by digest, once per platform, before it is signed.
#
#   scan-image-digest.sh <registry/repo@sha256:...> [platform ...]
#   default platforms: linux/amd64 linux/arm64
#
# Why by digest: a tag can move between scan and sign; a digest cannot. Scanning the exact
# manifest list we are about to sign means "signed" implies "scanned", for every architecture.
#
# Env:
#   TRIVY_USERNAME / TRIVY_PASSWORD  registry credentials (read by Trivy from env; never on argv)
#   TRIVY_INSECURE=true              allow a plain-HTTP registry (homelab Nexus :8082)
#   TRIVY_IMAGE                      scanner image (default: pinned in ci/tool-images.conf)
#   TRIVY_IGNOREFILE                 repo-relative ignore file (default .trivyignore.yaml)
#   TRIVY_CACHE_VOLUME               docker volume for the vuln DB cache (default trivy-cache)
#   HOST_WORKSPACE                   repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

REF="${1:?usage: scan-image-digest.sh <registry/repo@sha256:...> [platform ...]}"
shift
PLATFORMS=("$@")
[ "${#PLATFORMS[@]}" -gt 0 ] || PLATFORMS=(linux/amd64 linux/arm64)

if ! [[ "${REF}" =~ @sha256:[a-f0-9]{64}$ ]]; then
  echo "Refusing to scan '${REF}': pass an immutable @sha256: digest, not a tag." >&2
  exit 2
fi

# shellcheck source=lib/tool-images.sh
. "$(dirname "$0")/lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
IGNOREFILE="${TRIVY_IGNOREFILE:-.trivyignore.yaml}"
CACHE_VOLUME="${TRIVY_CACHE_VOLUME:-trivy-cache}"

EXTRA=()
[ "${TRIVY_INSECURE:-false}" = "true" ] && EXTRA+=(--insecure)
[ -f "${IGNOREFILE}" ] && EXTRA+=(--ignorefile "/workspace/${IGNOREFILE}")

for platform in "${PLATFORMS[@]}"; do
  echo "--> [V&V Security Gate] Trivy: ${REF} (${platform})"
  # --image-src remote: pull straight from the registry, never a same-named local image.
  # --platform: pick this architecture out of the manifest list; Trivy fails if it is absent.
  docker run --rm \
    --network host \
    -e TRIVY_USERNAME -e TRIVY_PASSWORD \
    -v "${CACHE_VOLUME}:/root/.cache/trivy" \
    -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
    -w /workspace \
    "${TRIVY_IMAGE}" image \
    --image-src remote \
    --platform "${platform}" \
    --severity HIGH,CRITICAL \
    --scanners vuln,secret \
    --exit-code 1 \
    --format table \
    "${EXTRA[@]}" \
    "${REF}"
done
echo "--> Scan passed for ${#PLATFORMS[@]} platform(s): ${PLATFORMS[*]}"
