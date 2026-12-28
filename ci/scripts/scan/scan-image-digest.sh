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
#   TRIVY_INSECURE=true              allow a plain-HTTP registry (tests only; Nexus has TLS)
#   TRIVY_IMAGE                      scanner image (default: pinned in ci/tool-images.conf)
#   TRIVY_IGNOREFILE                 repo-relative ignore file (default .trivyignore.yaml)
#   TRIVY_IGNORE_POLICY              optional repo-relative Rego ignore policy (whole-package
#                                    accepts the YAML file cannot express; builder image only)
#   TRIVY_CACHE_VOLUME               docker volume for the vuln DB cache (default trivy-cache-<ci tool>)
#   HOST_WORKSPACE                   repo path as the Docker host sees it (default $PWD; Jenkins DooD)
#   IMAGE_REPORT_DIR                 reports go here (default image-scan; upload as a CI artifact)
#   IMAGE_SCAN_LABEL                 report file prefix (default digest; builder image: builder)
#
# Reports (MCO-64), per platform, e.g. image-scan/digest-linux-amd64.{json,txt,html,sarif} and
# digest-linux-amd64-gate.txt. See ci/scripts/lib/trivy-image-reports.sh.
# Every platform is scanned and reported before the job fails, so one failing architecture does
# not hide the other's results.
set -euo pipefail

REF="${1:?usage: scan-image-digest.sh <registry/repo@sha256:...> [platform ...]}"
shift
PLATFORMS=("$@")
[ "${#PLATFORMS[@]}" -gt 0 ] || PLATFORMS=(linux/amd64 linux/arm64)

if ! [[ "${REF}" =~ @sha256:[a-f0-9]{64}$ ]]; then
  echo "Refusing to scan '${REF}': pass an immutable @sha256: digest, not a tag." >&2
  exit 2
fi

# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
# shellcheck source=../lib/trivy-image-reports.sh
. "$(dirname "$0")/../lib/trivy-image-reports.sh"   # image_scan_reports, IMAGE_REPORT_DIR
LABEL="${IMAGE_SCAN_LABEL:-digest}"
IGNOREFILE="${TRIVY_IGNOREFILE:-.trivyignore.yaml}"
# One cache volume PER CI TOOL. All four tools run on the same Docker host; with one shared
# volume, a Trivy DB download in one pipeline replaced trivy.db while another pipeline's Trivy
# was reading it, and that Trivy crashed (SIGSEGV in bbolt). GitLab pipeline #83, 2026-12-17.
if   [ -n "${GITLAB_CI:-}" ];      then CI_CACHE_TAG=gitlab
elif [ -n "${GITHUB_ACTIONS:-}" ]; then CI_CACHE_TAG=github
elif [ -n "${TF_BUILD:-}" ];       then CI_CACHE_TAG=azure
elif [ -n "${JENKINS_URL:-}" ];    then CI_CACHE_TAG=jenkins
else                                    CI_CACHE_TAG=local
fi
CACHE_VOLUME="${TRIVY_CACHE_VOLUME:-trivy-cache-${CI_CACHE_TAG}}"

SCAN_ARGS=()     # registry access: the scan itself
GATE_ARGS=()     # accepted findings: applied by the gate and the SARIF, never by the full report
[ "${TRIVY_INSECURE:-false}" = "true" ] && SCAN_ARGS+=(--insecure)
[ -f "${IGNOREFILE}" ] && GATE_ARGS+=(--ignorefile "/workspace/${IGNOREFILE}")
if [ -n "${TRIVY_IGNORE_POLICY:-}" ]; then
  [ -f "${TRIVY_IGNORE_POLICY}" ] || { echo "TRIVY_IGNORE_POLICY not found: ${TRIVY_IGNORE_POLICY}" >&2; exit 2; }
  GATE_ARGS+=(--ignore-policy "/workspace/${TRIVY_IGNORE_POLICY}")
fi
mkdir -p "${IMAGE_REPORT_DIR}"

echo "--> Trivy DB cache volume: ${CACHE_VOLUME}"
FAILED=()
for platform in "${PLATFORMS[@]}"; do
  name="${LABEL}-${platform//\//-}"
  echo "--> [V&V Security Gate] Trivy: ${REF} (${platform})"
  # --image-src remote: pull straight from the registry, never a same-named local image.
  # --platform: pick this architecture out of the manifest list; Trivy fails if it is absent.
  # Full scan to JSON on stdout (logs go to stderr): one registry read, every report from it.
  # A scan error (auth, missing platform, registry down) still stops the job here.
  docker run --rm \
    --network host \
    -e TRIVY_USERNAME -e TRIVY_PASSWORD "${NEXUS_CA_FLAGS[@]}" \
    -v "${CACHE_VOLUME}:/root/.cache/trivy" \
    -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
    -w /workspace \
    "${TRIVY_IMAGE}" image \
    --image-src remote \
    --platform "${platform}" \
    --scanners vuln,secret \
    --ignorefile "" \
    --exit-code 0 \
    --no-progress \
    --format json \
    "${SCAN_ARGS[@]}" \
    "${REF}" > "${IMAGE_REPORT_DIR}/${name}.json"
  image_scan_reports "${name}" "${GATE_ARGS[@]}" || FAILED+=("${platform}")
done
echo "--> Reports: ${IMAGE_REPORT_DIR}/${LABEL}-<platform>.{json,txt,html,sarif} and ${LABEL}-<platform>-gate.txt"
if [ "${#FAILED[@]}" -gt 0 ]; then
  echo "--> Scan FAILED (HIGH/CRITICAL outside ${IGNOREFILE}) on: ${FAILED[*]}" >&2
  exit 1
fi
echo "--> Scan passed for ${#PLATFORMS[@]} platform(s): ${PLATFORMS[*]}"
