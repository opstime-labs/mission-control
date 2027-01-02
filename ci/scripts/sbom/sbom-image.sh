#!/usr/bin/env bash
# CycloneDX SBOM of a PUSHED image, by digest, one per platform. Run after the digest scan,
# before signing; attest-sbom.sh then signs each SBOM onto the same digest.
#
#   sbom-image.sh <registry/repo@sha256:...> [platform ...]   (default linux/amd64 linux/arm64)
#   writes sbom/sbom-<os>-<arch>.cdx.json
#
# Trivy lists what it finds from package metadata: Ubuntu packages (libc6, openssl, ...), the
# .NET runtime and the app's NuGet packages (*.deps.json). It cannot see our own native library
# (no package metadata), so this script adds libsensor_hal.so as a first-party component, with
# the SHA-256 of the file actually inside that platform's image (fails if the file is missing).
#
# Env:
#   TRIVY_USERNAME / TRIVY_PASSWORD  registry credentials (read from env; never on argv)
#   TRIVY_INSECURE=true              plain-HTTP registry (tests only; Nexus has TLS)
#   SBOM_RUNNER                      docker (default, CI) | local (trivy + crane on PATH; tests)
#   SBOM_DIR                         output dir (default sbom)
#   GIT_COMMIT                       recorded as the native library's version (default: git HEAD)
#   SBOM_NATIVE_PATH                 path of our native library in the image (default
#                                    app/libsensor_hal.so); "none" for images without it (builder)
#   TRIVY_IMAGE, CRANE_IMAGE         pinned in ci/tool-images.conf

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Load shared library helpers (pinned tool images & Nexus CA flags)
# ------------------------------------------------------------------------------
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/tool-images.sh
. "${SCRIPTS}/lib/tool-images.sh"   # TRIVY_IMAGE, CRANE_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "${SCRIPTS}/lib/nexus-ca.sh"      # NEXUS_CACERT, NEXUS_CA_FLAGS

# ------------------------------------------------------------------------------
# 2. Parse arguments, enforce digest-only ref, and initialize defaults
# ------------------------------------------------------------------------------
REF="${1:?usage: sbom-image.sh <registry/repo@sha256:...> [platform ...]}"
shift
PLATFORMS=("$@")
[ "${#PLATFORMS[@]}" -gt 0 ] || PLATFORMS=(linux/amd64 linux/arm64)
[[ "${REF}" =~ @sha256:[a-f0-9]{64}$ ]] || { echo "Refusing '${REF}': pass an @sha256: digest, not a tag." >&2; exit 2; }

RUNNER="${SBOM_RUNNER:-docker}"
SBOM_DIR="${SBOM_DIR:-sbom}"
NATIVE_PATH="${SBOM_NATIVE_PATH:-app/libsensor_hal.so}"   # Dockerfile: WORKDIR /app, next to the .dll
COMMIT="${GIT_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}"

mkdir -p "${SBOM_DIR}"

# ------------------------------------------------------------------------------
# 3. Generate base CycloneDX SBOM via Trivy (inventory only, no DB scan)
# ------------------------------------------------------------------------------
trivy_sbom() {   # trivy_sbom <platform>  -> CycloneDX JSON on stdout
  local insecure=()
  [ "${TRIVY_INSECURE:-false}" = "true" ] && insecure=(--insecure)
  # No --scanners: a CycloneDX SBOM is an inventory; no vulnerability DB is needed.
  local args=(image --image-src remote --platform "$1" --format cyclonedx --quiet --cache-backend memory "${insecure[@]}" "${REF}")
  case "${RUNNER}" in
    local)  trivy "${args[@]}" ;;
    docker) docker run --rm --network host -e TRIVY_USERNAME -e TRIVY_PASSWORD "${NEXUS_CA_FLAGS[@]}" \
              "${TRIVY_IMAGE}" "${args[@]}" ;;
    *) echo "SBOM_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

# ------------------------------------------------------------------------------
# 4. Extract and SHA-256 hash the first-party native library from the image
# ------------------------------------------------------------------------------
native_sha256() {   # native_sha256 <platform>  -> hex digest of libsensor_hal.so in that image
  # shellcheck disable=SC2016  # expanded by the inner sh, not here
  local script='
    set -eu
    if [ -n "${TRIVY_USERNAME:-}" ]; then
      printf "%s" "$TRIVY_PASSWORD" | crane auth login "${REF%%/*}" -u "$TRIVY_USERNAME" --password-stdin >/dev/null 2>&1
    fi
    crane export $CRANE_FLAGS --platform "$PLATFORM" "$REF" - | tar -xOf - "$NATIVE_PATH" | sha256sum | cut -d" " -f1'
  local flags=""
  [ "${TRIVY_INSECURE:-false}" = "true" ] && flags="--insecure"
  case "${RUNNER}" in
    local)  REF="${REF}" PLATFORM="$1" NATIVE_PATH="${NATIVE_PATH}" CRANE_FLAGS="${flags}" sh -c "${script}" ;;
    docker) docker run --rm --network host -e TRIVY_USERNAME -e TRIVY_PASSWORD "${NEXUS_CA_FLAGS[@]}" \
              -e REF="${REF}" -e PLATFORM="$1" -e NATIVE_PATH="${NATIVE_PATH}" -e CRANE_FLAGS="${flags}" \
              --entrypoint sh "${CRANE_IMAGE}" -c "${script}" ;;
  esac
}

# ------------------------------------------------------------------------------
# 5. Build per-platform CycloneDX SBOMs and attach native library metadata
# ------------------------------------------------------------------------------
for platform in "${PLATFORMS[@]}"; do
  out="${SBOM_DIR}/sbom-${platform//\//-}.cdx.json"
  echo "--> [SBOM] ${REF} (${platform})"
  trivy_sbom "${platform}" > "${out}.trivy"

  if [ "${NATIVE_PATH}" = "none" ]; then   # no first-party native code in this image
    python3 -I "${SCRIPTS}/lib/sbom_add_native.py" --platform-only "${out}.trivy" "${out}" "${platform}"
    rm -f "${out}.trivy"
    echo "    $(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["components"]))' "${out}") components -> ${out}"
    continue
  fi

  sha="$(native_sha256 "${platform}")"
  # sha256 of empty input = the file was not in the image: fail rather than record a lie.
  if [ -z "${sha}" ] || [ "${sha}" = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ]; then
    echo "SBOM FAILED: /${NATIVE_PATH} not found in ${REF} (${platform})" >&2; exit 1
  fi

  python3 -I "${SCRIPTS}/lib/sbom_add_native.py" "${out}.trivy" "${out}" \
    "/${NATIVE_PATH}" "${sha}" "${COMMIT}" "${platform}"
  rm -f "${out}.trivy"
  echo "    $(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["components"]))' "${out}") components, libsensor_hal.so sha256:${sha:0:12}... -> ${out}"
done