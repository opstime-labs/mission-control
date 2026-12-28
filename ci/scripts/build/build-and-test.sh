#!/usr/bin/env bash
# Stage 2: deterministic build, tests, SAST, native memory-safety gates. Same for every CI tool.
#
#   ci/scripts/build/build-and-test.sh          (run from the repo root)
#
# Env (from the CI tool's secret store): REGISTRY_HOST NEXUS_USER NEXUS_PASS DOTNET_BUILDER_IMAGE
#   SONAR_TOKEN SONAR_HOST_URL SONAR_PROJECT_KEY NUGET_SOURCE_URL
#   COSIGN_PUBLIC_KEY_PATH (default ci/keys/cosign.pub): key the builder image must be signed by
#   BUILDER_VERIFY=skip   Jenkins only (DooD): digest pin without signature check, logged loudly
# Optional, for Docker-out-of-Docker agents (Jenkins controller in a container):
#   HOST_WORKSPACE      the workspace path as the Docker HOST sees it (default: $PWD)
#   DOCKER_NET_FLAGS    network/DNS flags for the builder (default: --network host)
# Outputs in the repo root: TestResults/ (TRX, JUnit, coverage), publish_raw/, licence-scan/, .nuget_packages/
#   (owned by the calling user).
set -euo pipefail
: "${DOTNET_BUILDER_IMAGE:?}" "${SONAR_TOKEN:?}" "${SONAR_HOST_URL:?}" "${SONAR_PROJECT_KEY:?}"
NUGET_SOURCE_URL="${NUGET_SOURCE_URL:-}"
# A pasted secret can end in a space or newline. NuGet then fails with a misleading "NU1100 ... not considered".
export NUGET_SOURCE_URL="${NUGET_SOURCE_URL//[[:space:]]/}"
HOST_WORKSPACE="${HOST_WORKSPACE:-$PWD}"
read -r -a NET_FLAGS <<< "${DOCKER_NET_FLAGS:---network host}"

# shellcheck source=../lib/nexus-docker-login.sh
. "$(dirname "$0")/../lib/nexus-docker-login.sh"
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS

# Supply chain (MCO-53): only run the build inside a builder image that is pinned BY DIGEST,
# signed by our Vault key and carries a signed SBOM. Pin format: registry/repo:tag@sha256:<digest>
# (tag for humans, digest wins). The GitLab builder child pipeline (ci/builder.gitlab-ci.yml) prints this line.
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
[[ "${DOTNET_BUILDER_IMAGE}" =~ ^([^@]+)@(sha256:[a-f0-9]{64})$ ]] \
  || { echo "Refusing: DOTNET_BUILDER_IMAGE must be pinned as repo:tag@sha256:<digest>" >&2; exit 2; }
BUILDER_NAME="${BASH_REMATCH[1]}"; BUILDER_DIGEST="${BASH_REMATCH[2]}"
# Drop the tag (verify and run by digest only); a ':' before the last '/' is the registry port.
[[ "${BUILDER_NAME##*/}" == *:* ]] && BUILDER_NAME="${BUILDER_NAME%:*}"
BUILDER_REF="${BUILDER_NAME}@${BUILDER_DIGEST}"
COSIGN_PUBLIC_KEY_PATH="${COSIGN_PUBLIC_KEY_PATH:-ci/keys/cosign.pub}"
if [ "${BUILDER_VERIFY:-true}" = "skip" ]; then
  # Jenkins only: its controller runs Docker-out-of-Docker and the verify scripts mount a temp dir
  # the host daemon cannot see. The digest pin still holds; the signature check is NOT RUN there.
  echo "WARNING: builder signature/SBOM verification skipped (BUILDER_VERIFY=skip); digest pin only." >&2
else
  echo "=== [STAGE 2] VERIFY BUILDER IMAGE ${BUILDER_REF} ==="
  "${SCRIPTS}/verify/verify-image.sh" "${BUILDER_REF}" "${COSIGN_PUBLIC_KEY_PATH}"
  SBOM_PLATFORMS=linux/amd64 SBOM_REQUIRE_NATIVE=false \
    "${SCRIPTS}/verify/verify-sbom.sh" "${BUILDER_REF}" "${COSIGN_PUBLIC_KEY_PATH}"
fi

# Packages are restored into the workspace (.nuget_packages/, git-ignored) so the licence scan,
# which runs outside the builder, can read each package's .nuspec (MCO-63).
# The build runs as the calling CI user, so every file it leaves in the workspace belongs to that user,
# also when the job is killed (MCO-73). That user has no account in the image: HOME=/tmp gives it a home.
# Secrets are passed by NAME (-e VAR), so their values never appear in the docker command line.
builder_run() {   # builder_run [restore]   (dotnet-build-test.sh: 'restore' = locked restore only)
  docker run --rm \
    --user "$(id -u):$(id -g)" \
    "${NET_FLAGS[@]}" \
    -v "$HOST_WORKSPACE:/workspace" -w /workspace \
    --tmpfs /tmp:rw,exec,nosuid,size=2048m \
    -e HOME=/tmp -e DOTNET_CLI_HOME=/tmp/.dotnet -e NUGET_PACKAGES=/workspace/.nuget_packages \
    -e PATH=/usr/local/bin:/usr/bin:/bin \
    -e DOTNET_CLI_TELEMETRY_OPTOUT=1 -e ContinuousIntegrationBuild=true \
    -e SONAR_TOKEN -e SONAR_HOST_URL -e SONAR_PROJECT_KEY -e NUGET_SOURCE_URL "${NEXUS_CA_FLAGS[@]}" \
    "$BUILDER_REF" \
    bash /workspace/ci/scripts/in-container/dotnet-build-test.sh "$@"
}

echo "=== [STAGE 2] LOCKED RESTORE + NUGET LICENCE GATE (before anything is built) ==="
builder_run restore
"${SCRIPTS}/scan/licence-scan.sh"   # reports in licence-scan/

echo "=== [STAGE 2] DETERMINISTIC BUILD, TEST & SAST ==="
builder_run
