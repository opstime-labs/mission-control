#!/usr/bin/env bash
# Sign a pushed image BY DIGEST with cosign, using a key that lives in Vault (Level 3).
# cosign hashes the signature payload and sends only the SHA-256 to Vault transit
# (hashivault://cosign); the ECDSA P-256 private key never leaves Vault.
# Usage: sign-image.sh <registry/repo@sha256:...>
# Env:   VAULT_ADDR, VAULT_TOKEN (sign-only, from vault-login.sh), VAULT_CACERT (pinned CA),
#        NEXUS_USER, NEXUS_PASS, REGISTRY_HOST, COSIGN_IMAGE
set -euo pipefail
# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # COSIGN_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
REF="${1:?usage: sign-image.sh <image@sha256:digest>}"
[[ "${REF}" == *@sha256:* ]] || { echo "Refusing to sign a tag; pass image@sha256:digest" >&2; exit 2; }
: "${VAULT_ADDR:?missing}" "${VAULT_TOKEN:?missing (log in to Vault first)}" "${VAULT_CACERT:?missing}" "${COSIGN_IMAGE:?missing}"

WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT INT TERM
cp "${VAULT_CACERT}" "${WORK}/vault-ca.crt"

# Registry login into a throwaway docker config, mounted into the cosign container
export DOCKER_CONFIG="${WORK}/docker"
mkdir -p "${DOCKER_CONFIG}"
echo "${NEXUS_PASS}" | docker login -u "${NEXUS_USER}" --password-stdin "${REGISTRY_HOST}" >/dev/null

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

# Empty signing config = no Rekor / TSA upload (homelab, private registry).
COSIGN signing-config create --out /work/signing-config.json
COSIGN sign --yes --key hashivault://cosign \
  --signing-config /work/signing-config.json \
  "${REF}"

# The same signature again in cosign's older format, for Kyverno at the K3s target (MCO-93). Kyverno 1.20
# finds the new format but fetches it over HTTPS only, with a certificate it trusts. Remove this call once
# the cluster has the homelab CA (setup-gitops.sh, MCO-95).
COSIGN sign --yes --key hashivault://cosign \
  --new-bundle-format=false --use-signing-config=false --tlog-upload=false \
  "${REF}"
echo "Signed ${REF} (Vault transit/cosign)"
