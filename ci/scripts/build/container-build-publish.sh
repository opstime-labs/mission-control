#!/usr/bin/env bash
# STAGE 4: container gate. Every CI tool calls this script; the CI file only maps its own
# variables and secrets to the env below.
#
#   1. Build a local amd64 candidate and Trivy-scan it (fail early, before anything is pushed).
#   2. PUBLISH=true only: build + push amd64/arm64 as ":<release>-candidate" ONLY, read the
#      pushed manifest-list DIGEST, scan that digest per platform, then write
#      IMAGE_DIGEST/IMAGE_REF to $IMAGE_ENV_FILE. ":<release>" and ":latest" are added later by
#      promote-image.sh, after signing, so they never name an unvetted image.
#      The env file is written only after the scan passes, so a later signing step never sees
#      an unscanned digest.
#
# Env:
#   REGISTRY_HOST IMAGE_NAME BUILD_NUMBER GIT_COMMIT   required
#   NUGET_SOURCE_URL     BuildKit secret for restore (may be empty)
#   TRIVY_SCAN           true|false (default true)
#   PUBLISH              true|false (default false; adapters set true on main)
#   TARGET_RELEASE_TAG NEXUS_USER NEXUS_PASS            required when PUBLISH=true
#   BUILDER_NAME         buildx builder for the multi-arch push (default ci-builder); give each
#                        CI tool its own name, they share one Docker host
#   IMAGE_ENV_FILE       default image.env (repo root)
#   HOST_WORKSPACE       repo path as the Docker host sees it (default $PWD; Jenkins DooD)
#   IMAGE_REPORT_DIR     scan reports (default image-scan; upload as a CI artifact, MCO-64):
#                        candidate-linux-amd64.* (local scan), digest-linux-<arch>.* (pushed digest)
set -euo pipefail
: "${REGISTRY_HOST:?}" "${IMAGE_NAME:?}" "${BUILD_NUMBER:?}" "${GIT_COMMIT:?}"
NUGET_SOURCE_URL="${NUGET_SOURCE_URL:-}"
# A pasted secret can end in a space or newline. NuGet then fails with a misleading "NU1100 ... not considered".
export NUGET_SOURCE_URL="${NUGET_SOURCE_URL//[[:space:]]/}"
export HOST_WORKSPACE="${HOST_WORKSPACE:-$PWD}"
TRIVY_SCAN="$(printf %s "${TRIVY_SCAN:-true}" | tr "[:upper:]" "[:lower:]")"   # Azure renders True
PUBLISH="$(printf %s "${PUBLISH:-false}" | tr "[:upper:]" "[:lower:]")"
BUILDER_NAME="${BUILDER_NAME:-ci-builder}"
IMAGE_ENV_FILE="${IMAGE_ENV_FILE:-image.env}"
# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # TRIVY_IMAGE, BINFMT_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
# shellcheck source=../lib/trivy-image-reports.sh
. "$(dirname "$0")/../lib/trivy-image-reports.sh"   # image_scan_reports, IMAGE_REPORT_DIR
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"

LOCAL_SCAN_TAG="${IMAGE_NAME}:scan-${BUILD_NUMBER}"
WORK="$(mktemp -d)"                       # per-run temp files: no clashes between CI tools
cleanup() { docker rmi "$LOCAL_SCAN_TAG" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
: > "$IMAGE_ENV_FILE"                     # always exists (GitLab dotenv), empty unless published
mkdir -p "$IMAGE_REPORT_DIR"              # always exists (CI artifact)
rm -f "$IMAGE_REPORT_DIR"/candidate-* "$IMAGE_REPORT_DIR"/digest-*   # no stale reports from a reused workspace

# shellcheck disable=SC2054  # the commas are inside --secret arguments
BUILD_ARGS=(--allow network.host
  --build-arg "BUILD_NUMBER=${BUILD_NUMBER}" --build-arg "GIT_COMMIT=${GIT_COMMIT}"
  --secret id=nuget_source_url,env=NUGET_SOURCE_URL --secret "id=nexus_ca,src=${NEXUS_CACERT}" -f Dockerfile)

echo "=== [STAGE 4] CONTAINER GATE ==="
echo "--> Building local amd64 candidate (chiseled runtime)..."
docker buildx build --builder default --pull --load "${BUILD_ARGS[@]}" -t "$LOCAL_SCAN_TAG" .

if [ "$TRIVY_SCAN" = "true" ]; then
  echo "--> [Security gate] Trivy scan of the local candidate (fail early)..."
  # Full scan to JSON on stdout; gate + reports from it (ci/scripts/lib/trivy-image-reports.sh).
  docker run --rm \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$HOST_WORKSPACE:/workspace:ro" -w /workspace \
    "$TRIVY_IMAGE" image \
    --scanners vuln,secret --ignorefile "" --exit-code 0 --no-progress --format json \
    "$LOCAL_SCAN_TAG" > "$IMAGE_REPORT_DIR/candidate-linux-amd64.json"
  image_scan_reports candidate-linux-amd64 --ignorefile /workspace/.trivyignore.yaml || {
    echo "--> Candidate scan FAILED: HIGH/CRITICAL outside .trivyignore.yaml (reports in $IMAGE_REPORT_DIR/)" >&2
    exit 1; }
else
  echo "WARNING: TRIVY_SCAN=false: candidate NOT scanned." >&2
fi
docker rmi "$LOCAL_SCAN_TAG" >/dev/null 2>&1 || true

if [ "$PUBLISH" != "true" ]; then
  echo "--> PUBLISH=false: nothing pushed."
  exit 0
fi
: "${TARGET_RELEASE_TAG:?}"

# shellcheck source=../lib/nexus-docker-login.sh
. "$SCRIPTS/lib/nexus-docker-login.sh"
trap 'nexus_docker_logout; cleanup' EXIT

echo "--> QEMU + buildx builder '$BUILDER_NAME' (host network)..."
docker run --privileged --rm "$BINFMT_IMAGE" --install all >/dev/null
printf '[registry."%s"]\nca = ["%s"]\n' "$REGISTRY_HOST" "$NEXUS_CACERT" > "$WORK/buildkitd.toml"
docker buildx rm "$BUILDER_NAME" >/dev/null 2>&1 || true
docker buildx create --name "$BUILDER_NAME" --driver docker-container \
  --driver-opt network=host \
  --buildkitd-flags '--allow-insecure-entitlement network.host' \
  --config "$WORK/buildkitd.toml" >/dev/null
docker buildx inspect "$BUILDER_NAME" --bootstrap >/dev/null

IMAGE="${REGISTRY_HOST}/${IMAGE_NAME}"
CANDIDATE_TAG="${TARGET_RELEASE_TAG}-candidate"
echo "--> Building & pushing ${IMAGE}:${CANDIDATE_TAG} (amd64, arm64); release tags come after signing..."
docker buildx build --builder "$BUILDER_NAME" --platform linux/amd64,linux/arm64 "${BUILD_ARGS[@]}" \
  -t "${IMAGE}:${CANDIDATE_TAG}" \
  --metadata-file "$WORK/buildx-meta.json" --push .

# Sign, verify and deploy this digest, never the tag (a tag can move; a digest cannot).
IMAGE_DIGEST=$(grep -o '"containerimage.digest": *"sha256:[a-f0-9]\{64\}"' "$WORK/buildx-meta.json" \
  | grep -o 'sha256:[a-f0-9]\{64\}' || true)
[ -n "$IMAGE_DIGEST" ] || { echo "Could not read pushed image digest" >&2; exit 1; }

if [ "$TRIVY_SCAN" = "true" ]; then
  TRIVY_USERNAME="$NEXUS_USER" TRIVY_PASSWORD="$NEXUS_PASS" \
    "$SCRIPTS/scan/scan-image-digest.sh" "${IMAGE}@${IMAGE_DIGEST}" linux/amd64 linux/arm64
else
  echo "WARNING: TRIVY_SCAN=false: pushed digest NOT scanned." >&2
fi

printf 'IMAGE_DIGEST=%s\nIMAGE_REF=%s@%s\n' "$IMAGE_DIGEST" "$IMAGE" "$IMAGE_DIGEST" > "$IMAGE_ENV_FILE"
echo "--> Pushed ${IMAGE}@${IMAGE_DIGEST}"
docker buildx prune --builder "$BUILDER_NAME" -f --filter "until=24h" >/dev/null || true
