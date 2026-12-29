#!/usr/bin/env bash
# Build the UNSIGNED parts of the firmware-style image (MCO-80). Signing is a separate step, so the
# compiler never runs in a job that can log in to Vault: ci/scripts/sign/sign-firmware.sh.
#
# Out (firmware_dist/):
#   <name>.header        1024 bytes of key=value text, newline padded. This is what gets signed.
#   <name>.payload       tar.gz with the aarch64 binaries and licence notices; its size and SHA-256 are in the header.
#   <name>.img.cdx.json  SBOM of the image; its SHA-256 is in the header too, so the signature covers it (MCO-90).
#
# Env:
#   TARGET_RELEASE_TAG   required; becomes the firmware version
#   FW_CONF              default infra/firmware/firmware.conf
#   OUT_DIR              default firmware_dist
#   FW_REBUILD=1         compile again even if Docker has the result cached (used by the test)
#
# The same commit and the same toolchain packages give the same bytes (timestamps come from the commit).

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate inputs, load config & prepare workspaces
# ------------------------------------------------------------------------------
: "${TARGET_RELEASE_TAG:?}"
# Guard against invalid characters or path traversal in filenames and header fields
[[ "${TARGET_RELEASE_TAG}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || { echo "Invalid version: ${TARGET_RELEASE_TAG}" >&2; exit 2; }

# shellcheck source=../../../infra/firmware/firmware.conf
. "${FW_CONF:-infra/firmware/firmware.conf}"

OUT_DIR="${OUT_DIR:-firmware_dist}"
NAME="mission-control-fw-${TARGET_RELEASE_TAG}"

# Anchor metadata and archive timestamps to HEAD so builds are reproducible
COMMIT="$(git rev-parse HEAD)"; EPOCH="$(git show -s --format=%ct HEAD)"
HEADER_SIZE=1024

# Always remove the temp rootfs directory on exit (even if the build fails)
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
rm -rf "${OUT_DIR}"; mkdir -p "${OUT_DIR}"

# ------------------------------------------------------------------------------
# 2. Cross-compile via Docker (runs firmware-cross-build.sh inside the image)
#    Exports the resulting bin/, lib/, and licenses/ tree directly to ${WORK}/root.
# ------------------------------------------------------------------------------
echo "=== FIRMWARE: CROSS-COMPILE FOR ${FW_COMPATIBLE} (aarch64) ==="
CACHE_ARGS=(); [ -z "${FW_REBUILD:-}" ] || CACHE_ARGS=(--no-cache-filter build)
docker buildx build --builder default --progress plain "${CACHE_ARGS[@]}" -f infra/firmware/Dockerfile \
  --build-arg "FW_MAX_GLIBC=${FW_MAX_GLIBC}" --output "type=local,dest=${WORK}/root" .

# ------------------------------------------------------------------------------
# 3. Package reproducible payload archive (.payload)
#    Normalizes permissions, file order, ownership, and timestamps so identical
#    inputs always produce byte-for-byte identical tar.gz output.
# ------------------------------------------------------------------------------
echo "=== FIRMWARE: PACK ==="
chmod 755 "${WORK}/root" "${WORK}/root/bin" "${WORK}/root/lib" "${WORK}/root/licenses" "${WORK}/root/bin/sensor-selftest"
chmod 644 "${WORK}/root/lib/libsensor_hal.so" "${WORK}/root/licenses/cJSON.txt"

# gzip -n omits the original filename and timestamp from the gzip header
tar --sort=name --mtime="@${EPOCH}" --owner=0 --group=0 --numeric-owner --format=ustar \
  -C "${WORK}/root" -cf - bin lib licenses | gzip -n -9 > "${OUT_DIR}/${NAME}.payload"

# ------------------------------------------------------------------------------
# 4. Generate CycloneDX SBOM (.img.cdx.json)
#    Runs Python in isolated mode (-I) to avoid picking up untrusted site/env paths.
# ------------------------------------------------------------------------------
echo "=== FIRMWARE: SBOM ==="
SBOM="${OUT_DIR}/${NAME}.img.cdx.json"
python3 -I ci/scripts/lib/firmware_sbom.py make "${OUT_DIR}/${NAME}.payload" "${SBOM}" \
  "${TARGET_RELEASE_TAG}" "${COMMIT}" "${EPOCH}" "${FW_COMPATIBLE}"

# ------------------------------------------------------------------------------
# 5. Build & pad the fixed-size 1024-byte header (.header)
#    Binds the payload and SBOM hashes into the manifest that sign-firmware.sh signs.
# ------------------------------------------------------------------------------
HEADER="${OUT_DIR}/${NAME}.header"
cat > "${HEADER}" <<EOF
format=mission-control-fw-v1
product=${FW_PRODUCT}
compatible=${FW_COMPATIBLE}
arch=aarch64
version=${TARGET_RELEASE_TAG}
security_version=${FW_SECURITY_VERSION}
git_commit=${COMMIT}
payload_size=$(stat -c %s "${OUT_DIR}/${NAME}.payload")
payload_sha256=$(sha256sum "${OUT_DIR}/${NAME}.payload" | cut -d' ' -f1)
sbom_sha256=$(sha256sum "${SBOM}" | cut -d' ' -f1)
EOF

# Pad the remainder of the header with newlines so it is always exactly HEADER_SIZE bytes
PAD=$(( HEADER_SIZE - $(stat -c %s "${HEADER}") ))
[ "${PAD}" -ge 0 ] || { echo "Header is over ${HEADER_SIZE} bytes" >&2; exit 1; }
head -c "${PAD}" /dev/zero | tr '\0' '\n' >> "${HEADER}"

# Print only non-empty header lines (hides the trailing newline padding in logs)
grep . "${HEADER}"
echo "--> Built ${OUT_DIR}/${NAME}.{header,payload,img.cdx.json} (NOT signed yet)"