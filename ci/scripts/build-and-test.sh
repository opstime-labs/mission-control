#!/usr/bin/env bash
# Stage 2: deterministic build, tests, SAST, native memory-safety gates. Same for every CI tool.
#
#   ci/scripts/build-and-test.sh          (run from the repo root)
#
# Env (from the CI tool's secret store): REGISTRY_HOST NEXUS_USER NEXUS_PASS DOTNET_BUILDER_IMAGE
#   SONAR_TOKEN SONAR_HOST_URL SONAR_PROJECT_KEY NUGET_SOURCE_URL
# Outputs in the repo root: TestResults/*.trx, publish_raw/ (owned by the calling user).
set -euo pipefail
: "${DOTNET_BUILDER_IMAGE:?}" "${SONAR_TOKEN:?}" "${SONAR_HOST_URL:?}" "${SONAR_PROJECT_KEY:?}"
export NUGET_SOURCE_URL="${NUGET_SOURCE_URL:-}"

# shellcheck source=lib/nexus-docker-login.sh
. "$(dirname "$0")/lib/nexus-docker-login.sh"

echo "=== [STAGE 2] DETERMINISTIC RESTORE, BUILD, TEST & SAST ==="
# Secrets are passed by NAME (-e VAR), so their values never appear in the docker command line.
docker run --rm \
  --user root \
  --network host \
  -v "$PWD:/workspace" -w /workspace \
  --tmpfs /tmp:rw,exec,nosuid,size=2048m \
  -e HOME=/tmp -e DOTNET_CLI_HOME=/tmp/.dotnet -e NUGET_PACKAGES=/tmp/.nuget/packages \
  -e PATH=/usr/local/bin:/usr/bin:/bin \
  -e DOTNET_CLI_TELEMETRY_OPTOUT=1 -e ContinuousIntegrationBuild=true \
  -e SONAR_TOKEN -e SONAR_HOST_URL -e SONAR_PROJECT_KEY -e NUGET_SOURCE_URL \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  "$DOTNET_BUILDER_IMAGE" \
  bash /workspace/ci/scripts/in-container/dotnet-build-test.sh
