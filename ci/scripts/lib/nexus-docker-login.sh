# shellcheck shell=bash
# Source me: log in to the Nexus registry with PRIVATE, per-job Docker credentials.
#   . ci/scripts/lib/nexus-docker-login.sh     (needs REGISTRY_HOST, NEXUS_USER, NEXUS_PASS)
# Why: all CI agents on the homelab run as one user and share ~/.docker/config.json, so another
# job's "docker logout" would drop our credentials mid-push (401). Logs out and cleans up on EXIT.
: "${REGISTRY_HOST:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"
export BUILDX_CONFIG="${BUILDX_CONFIG:-$HOME/.docker/buildx}"   # builder state stays shared
DOCKER_CONFIG="$(mktemp -d)"; export DOCKER_CONFIG
if [ -d "$HOME/.docker/cli-plugins" ]; then ln -s "$HOME/.docker/cli-plugins" "$DOCKER_CONFIG/cli-plugins"; fi
nexus_docker_logout() { docker logout "$REGISTRY_HOST" >/dev/null 2>&1 || true; rm -rf "$DOCKER_CONFIG"; }
trap nexus_docker_logout EXIT   # set first: cleans up even if login fails (callers may chain it)
printf '%s' "$NEXUS_PASS" | docker login -u "$NEXUS_USER" --password-stdin "$REGISTRY_HOST" >/dev/null
