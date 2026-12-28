#!/usr/bin/env bash
# Build, push and vet the CI builder image (infra/builder), MCO-53. Same controls as the release
# image: pushed once under an immutable tag, then everything happens BY DIGEST:
#   1. refuse if the tag already exists in Nexus (a tag is never re-pushed: bump -rN instead)
#   2. build + push linux/amd64, read the pushed digest
#   3. Trivy scan of that digest (HIGH/CRITICAL fail; accepted findings with expiry in
#      infra/builder/.trivyignore.yaml (by CVE) and infra/builder/trivy-ignore.rego (by package),
#      separate from the app's ignore file)
#   4. CycloneDX SBOM of that digest -> sbom/sbom-linux-amd64.cdx.json
#   5. write builder.env: BUILDER_REF=registry/repo@sha256:... (sign/verify this),
#      BUILDER_PIN=registry/repo:tag@sha256:... (what the pipelines pin: tag for humans, digest wins)
# Signing + SBOM attestation happen after this, in the CI job (Vault token only there).
#
# Env: REGISTRY_HOST NEXUS_USER NEXUS_PASS     required
#      BUILDER_NAME  buildx builder (default builder-image)
#      HOST_WORKSPACE (default $PWD)
set -euo pipefail
: "${REGISTRY_HOST:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/tool-images.sh
. "${SCRIPTS}/lib/tool-images.sh"   # CRANE_IMAGE, TRIVY_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "${SCRIPTS}/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
# shellcheck source=/dev/null
. infra/builder/image.env            # BUILDER_REPO, BUILDER_TAG: the one place the tag is set
: "${BUILDER_REPO:?}" "${BUILDER_TAG:?}"
IMAGE="${REGISTRY_HOST}/${BUILDER_REPO}"
BUILDER_NAME="${BUILDER_NAME:-builder-image}"
WORK="$(mktemp -d)"
# shellcheck source=../lib/nexus-docker-login.sh
. "${SCRIPTS}/lib/nexus-docker-login.sh"
trap 'nexus_docker_logout; rm -rf "${WORK}"' EXIT

echo "=== [BUILDER IMAGE] ${IMAGE}:${BUILDER_TAG} ==="
# 1. Immutable tags: pipelines pin by digest, but a re-pushed tag would still confuse people.
export NEXUS_USER NEXUS_PASS REGISTRY_HOST IMAGE BUILDER_TAG
if docker run --rm --network host -e NEXUS_USER -e NEXUS_PASS -e REGISTRY_HOST -e IMAGE -e BUILDER_TAG "${NEXUS_CA_FLAGS[@]}" \
     --entrypoint sh "${CRANE_IMAGE}" -c '
       printf "%s" "$NEXUS_PASS" | crane auth login "$REGISTRY_HOST" -u "$NEXUS_USER" --password-stdin >/dev/null 2>&1
       crane digest "$IMAGE:$BUILDER_TAG" >/dev/null 2>&1'; then
  echo "Refusing: ${IMAGE}:${BUILDER_TAG} already exists. Bump the -rN suffix in infra/builder/image.env." >&2
  exit 1
fi

# 2. Build + push (amd64 only: the image sets JAVA_HOME to the amd64 JDK path).
printf '[registry."%s"]\nca = ["%s"]\n' "${REGISTRY_HOST}" "${NEXUS_CACERT}" > "${WORK}/buildkitd.toml"
docker buildx rm "${BUILDER_NAME}" >/dev/null 2>&1 || true
docker buildx create --name "${BUILDER_NAME}" --driver docker-container --driver-opt network=host \
  --config "${WORK}/buildkitd.toml" >/dev/null
docker buildx build --builder "${BUILDER_NAME}" --pull --platform linux/amd64 \
  -t "${IMAGE}:${BUILDER_TAG}" --metadata-file "${WORK}/meta.json" --push infra/builder
DIGEST=$(grep -o '"containerimage.digest": *"sha256:[a-f0-9]\{64\}"' "${WORK}/meta.json" \
  | grep -o 'sha256:[a-f0-9]\{64\}' || true)
[ -n "${DIGEST}" ] || { echo "Could not read the pushed digest" >&2; exit 1; }
REF="${IMAGE}@${DIGEST}"
echo "--> Pushed ${IMAGE}:${BUILDER_TAG} = ${DIGEST}"

# 3. Scan the pushed digest (its own ignore file: builder findings are not app findings).
#    Reports: image-scan/builder-linux-amd64.* (MCO-64).
TRIVY_USERNAME="${NEXUS_USER}" TRIVY_PASSWORD="${NEXUS_PASS}" \
TRIVY_IGNOREFILE=infra/builder/.trivyignore.yaml TRIVY_IGNORE_POLICY=infra/builder/trivy-ignore.rego \
IMAGE_SCAN_LABEL=builder \
  "${SCRIPTS}/scan/scan-image-digest.sh" "${REF}" linux/amd64

# 4. SBOM of the same digest (no first-party native code in this image).
TRIVY_USERNAME="${NEXUS_USER}" TRIVY_PASSWORD="${NEXUS_PASS}" \
SBOM_NATIVE_PATH=none "${SCRIPTS}/sbom/sbom-image.sh" "${REF}" linux/amd64

# 5. Hand the digest to the signing step, and print the line to pin in the pipelines.
printf 'BUILDER_REF=%s\nBUILDER_PIN=%s:%s@%s\n' "${REF}" "${IMAGE}" "${BUILDER_TAG}" "${DIGEST}" > builder.env
echo "--> Vetted. After signing, pin this in the four pipeline files:"
echo "    DOTNET_BUILDER_IMAGE=${IMAGE}:${BUILDER_TAG}@${DIGEST}"
docker buildx rm "${BUILDER_NAME}" >/dev/null 2>&1 || true
