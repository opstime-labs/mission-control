#!/usr/bin/env bash
# ==============================================================================
# Generate CycloneDX SBOM for Raw Release Contents (publish_raw/)
# ==============================================================================
# CycloneDX SBOM of the RAW release contents (publish_raw/), MCO-55. The container image already
# has a signed SBOM per platform (sbom-image.sh); this is the same inventory for the tarball.
#
#   sbom-raw.sh <dir> <out.cdx.json>        (<dir> relative to the workspace, e.g. publish_raw)
#
# Trivy "fs" lists the NuGet packages from the app's *.deps.json. It cannot see our own native
# library, so libsensor_hal.so is added as a first-party component with the SHA-256 of the file
# in <dir>. The archive holds no OS packages: the C library comes from the target host, recorded
# as a property (sbom_add_native.py --host-libc). The SBOM's own SHA-256 goes into the signed
# provenance (make_provenance.py), so the SBOM needs no signature of its own.
#
# Env: SBOM_RUNNER docker (default, CI) | local (trivy on PATH; tests)
#      GIT_COMMIT (default: git HEAD)   SBOM_PLATFORM (default linux/amd64: built in the builder)
#      HOST_WORKSPACE (default $PWD; Jenkins DooD)   TRIVY_IMAGE pinned in ci/tool-images.conf
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Load pinned tool image definitions
# ------------------------------------------------------------------------------
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"

# shellcheck source=../lib/tool-images.sh
. "${SCRIPTS}/lib/tool-images.sh"   # TRIVY_IMAGE (pinned)

# ------------------------------------------------------------------------------
# 2. Validate arguments and required inputs
# ------------------------------------------------------------------------------
DIR="${1:?usage: sbom-raw.sh <dir> <out.cdx.json>}"; OUT="${2:?missing output path}"

# Reject absolute paths and parent-directory traversal to keep <dir> inside the workspace.
case "${DIR}" in /*|*..*) echo "sbom-raw.sh: <dir> must be a relative path inside the workspace" >&2; exit 2;; esac
[ -d "${DIR}" ] || { echo "sbom-raw.sh: ${DIR} not found" >&2; exit 2; }

# Ensure our first-party native library exists and is non-empty before scanning.
NATIVE="${DIR}/libsensor_hal.so"
[ -s "${NATIVE}" ] || { echo "sbom-raw.sh: ${NATIVE} missing: the release must ship the native library" >&2; exit 1; }

COMMIT="${GIT_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}"
PLATFORM="${SBOM_PLATFORM:-linux/amd64}"

# ------------------------------------------------------------------------------
# 3. Run Trivy filesystem scan (offline, inventory only)
# ------------------------------------------------------------------------------
# Inventory only: no vulnerability DB, no network, read-only input.
ARGS=(fs --format cyclonedx --quiet --cache-backend memory --skip-version-check)

case "${SBOM_RUNNER:-docker}" in
  local)  trivy "${ARGS[@]}" "${DIR}" > "${OUT}.trivy" ;;
  docker) docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp \
            -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" -w /workspace \
            "${TRIVY_IMAGE}" "${ARGS[@]}" "${DIR}" > "${OUT}.trivy" ;;
  *) echo "SBOM_RUNNER must be docker or local" >&2; exit 2 ;;
esac

# ------------------------------------------------------------------------------
# 4. Append first-party native library metadata & clean up
# ------------------------------------------------------------------------------
SHA="$(sha256sum "${NATIVE}" | cut -d' ' -f1)"

# Run Python in isolated mode (-I) to prevent untrusted local imports.
python3 -I "${SCRIPTS}/lib/sbom_add_native.py" --host-libc "${OUT}.trivy" "${OUT}" \
  libsensor_hal.so "${SHA}" "${COMMIT}" "${PLATFORM}"

rm -f "${OUT}.trivy"

echo "--> [SBOM] ${DIR}: $(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["components"]))' "${OUT}") components, libsensor_hal.so sha256:${SHA:0:12}... -> ${OUT}"