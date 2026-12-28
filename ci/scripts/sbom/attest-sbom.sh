#!/usr/bin/env bash
# Sign each SBOM onto the image digest as a cosign attestation (in-toto, predicate CycloneDX),
# with the same Vault key as the image signature. The private key never leaves Vault.
#
#   attest-sbom.sh <registry/repo@sha256:...> <sbom.cdx.json> [...]
#
# Env:   VAULT_ADDR, VAULT_TOKEN (sign-only), VAULT_CACERT     when COSIGN_KEY is hashivault://
#        NEXUS_USER, NEXUS_PASS, REGISTRY_HOST                  registry login (skipped if unset)
#        COSIGN_KEY      default hashivault://cosign (tests: a local key file, COSIGN_PASSWORD)
#        COSIGN_RUNNER   docker (default, CI) | local (cosign on PATH; tests)
#        COSIGN_IMAGE    pinned in ci/tool-images.conf
set -euo pipefail
# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # COSIGN_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$(dirname "$0")/../lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
REF="${1:?usage: attest-sbom.sh <image@sha256:digest> <sbom.json> [...]}"
shift
[ "$#" -gt 0 ] || { echo "No SBOM files given" >&2; exit 2; }
[[ "${REF}" == *@sha256:* ]] || { echo "Refusing to attest a tag; pass image@sha256:digest" >&2; exit 2; }
KEY="${COSIGN_KEY:-hashivault://cosign}"
RUNNER="${COSIGN_RUNNER:-docker}"

WORK="$(mktemp -d)"
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT INT TERM
if [[ "${KEY}" == hashivault://* ]]; then
  : "${VAULT_ADDR:?missing}" "${VAULT_TOKEN:?missing (log in to Vault first)}" "${VAULT_CACERT:?missing}"
  cp "${VAULT_CACERT}" "${WORK}/vault-ca.crt"
else
  cp "${KEY}" "${WORK}/cosign.key"; KEY=/work/cosign.key
fi
export DOCKER_CONFIG="${WORK}/docker"
mkdir -p "${DOCKER_CONFIG}"
if [ -n "${NEXUS_USER:-}" ]; then
  echo "${NEXUS_PASS:?}" | docker login -u "${NEXUS_USER}" --password-stdin "${REGISTRY_HOST:?}" >/dev/null
fi

COSIGN() {   # paths under /work are the work dir in both runners
  case "${RUNNER}" in
    local)
      local a args=()
      for a in "$@"; do args+=("${a//\/work/${WORK}}"); done
      cosign "${args[@]}"   # local: VAULT_CACERT from the environment as is
      ;;
    docker)
      docker run --rm --network host \
        -u "$(id -u):$(id -g)" \
        -e VAULT_ADDR -e VAULT_TOKEN -e COSIGN_PASSWORD \
        -e VAULT_CACERT=/work/vault-ca.crt \
        -e DOCKER_CONFIG=/work/docker \
        -v "${WORK}:/work" -w /work "${NEXUS_CA_FLAGS[@]}" \
        "${COSIGN_IMAGE}" "$@"
      ;;
    *) echo "COSIGN_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

# Empty signing config = no Rekor / TSA upload (homelab, private registry), as in sign-image.sh.
COSIGN signing-config create --out /work/signing-config.json
i=0
for sbom in "$@"; do
  i=$((i + 1))
  cp "${sbom}" "${WORK}/sbom-${i}.json"
  COSIGN attest --yes --key "${KEY}" \
    --type cyclonedx --predicate "/work/sbom-${i}.json" \
    --signing-config /work/signing-config.json \
    "${REF}"
  echo "--> Attested $(basename "${sbom}") onto ${REF}"
done
