# shellcheck shell=bash
# Source me: Nexus over HTTPS with the pinned homelab CA (MCO-95). Gives:
#   NEXUS_CACERT       the CA file for programs on this machine (curl --cacert, buildx)
#   NEXUS_CA_FLAGS     docker run flags, so Go and .NET programs in a container trust that CA too, next to
#                      the public ones of their image
# Env: NEXUS_CACERT (default ci/keys/homelab-ca.crt), HOST_WORKSPACE (repo path as the Docker host sees it;
#      Jenkins DooD)
if [ -z "${NEXUS_CACERT:-}" ]; then
  _nexus_repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  NEXUS_CACERT="${_nexus_repo}/ci/keys/homelab-ca.crt"
  NEXUS_CACERT_HOST="${HOST_WORKSPACE:-${_nexus_repo}}/ci/keys/homelab-ca.crt"
  unset _nexus_repo
fi
NEXUS_CACERT_HOST="${NEXUS_CACERT_HOST:-${NEXUS_CACERT}}"
export NEXUS_CACERT NEXUS_CACERT_HOST   # a script called by this one uses the same files
[ -s "${NEXUS_CACERT}" ] || { echo "CA certificate for Nexus not found: ${NEXUS_CACERT}" >&2; exit 1; }
# shellcheck disable=SC2034  # used by the scripts that source this
NEXUS_CA_FLAGS=(-v "${NEXUS_CACERT_HOST}:/nexus-ca/ca.crt:ro" -e SSL_CERT_DIR=/etc/ssl/certs:/nexus-ca)
