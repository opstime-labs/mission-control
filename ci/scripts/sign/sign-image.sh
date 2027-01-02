#!/usr/bin/env bash
# ==============================================================================
# Sign a Container Image by Digest Using Cosign + HashiCorp Vault Transit
# ==============================================================================
# Sign a pushed image BY DIGEST with cosign, using a key that lives in Vault (Level 3).
# cosign hashes the signature payload and sends only the SHA-256 to Vault transit
# (hashivault://cosign); the ECDSA P-256 private key never leaves Vault.
#
# Usage: sign-image.sh <registry/repo@sha256:...>
#
# Env:   VAULT_ADDR     Vault server URL
#        VAULT_TOKEN    sign-only token, from vault-login.sh
#        VAULT_CACERT   pinned CA certificate for Vault TLS
#        NEXUS_USER     registry username
#        NEXUS_PASS     registry password
#        REGISTRY_HOST  private Nexus registry hostname
#        COSIGN_IMAGE   pinned cosign container image (from tool-images.sh)
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Load shared library helpers (pinned tool image & Nexus CA flags)
# ------------------------------------------------------------------------------
# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # COSIGN_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"      # NEXUS_CACERT, NEXUS_CA_FLAGS

# ------------------------------------------------------------------------------
# 2. Validate image reference (digest only) and required environment variables
# ------------------------------------------------------------------------------
REF="${1:?usage: sign-image.sh <image@sha256:digest>}"
[[ "${REF}" == *@sha256:* ]] || { echo "Refusing to sign a tag; pass image@sha256:digest" >&2; exit 2; }

: "${VAULT_ADDR:?missing}" "${VAULT_TOKEN:?missing (log in to Vault first)}" "${VAULT_CACERT:?missing}" "${COSIGN_IMAGE:?missing}"

# ------------------------------------------------------------------------------
# 3. Create isolated temp workspace & copy pinned Vault CA
# ------------------------------------------------------------------------------
WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT INT TERM

cp "${VAULT_CACERT}" "${WORK}/vault-ca.crt"

# ------------------------------------------------------------------------------
# 4. Log in to Nexus using a throwaway Docker config
# ------------------------------------------------------------------------------
# Redirect `docker login` to write credentials into a throwaway dir (mounted into cosign, deleted on exit).
export DOCKER_CONFIG="${WORK}/docker"
mkdir -p "${DOCKER_CONFIG}"
echo "${NEXUS_PASS}" | docker login -u "${NEXUS_USER}" --password-stdin "${REGISTRY_HOST}" >/dev/null

# ------------------------------------------------------------------------------
# 5. Helper wrapper to run the pinned cosign container
# ------------------------------------------------------------------------------
COSIGN() {
  # -e VAR (no value) passes the variable from this shell: the token is not on the command line.
  docker run --rm --network host \
    -u "$(id -u):$(id -g)" \
    -e VAULT_ADDR -e VAULT_TOKEN \
    -e VAULT_CACERT=/work/vault-ca.crt \
    -e DOCKER_CONFIG=/work/docker \
    -v "${WORK}:/work" -w /work "${NEXUS_CA_FLAGS[@]}" \
    "${COSIGN_IMAGE}" "$@"
}

# ------------------------------------------------------------------------------
# 6. Create empty signing config (private registry) & sign the image digest
# ------------------------------------------------------------------------------
# Write an empty signing config so cosign skips uploading to public Rekor/TSA transparency logs.
# Keeps signing local to the private homelab registry without external network calls.
COSIGN signing-config create --out /work/signing-config.json

COSIGN sign --yes --key hashivault://cosign \
  --signing-config /work/signing-config.json \
  "${REF}"

echo "Signed ${REF} (Vault transit/cosign)"