#!/usr/bin/env bash
# Copy the signed firmware image to the Raspberry Pi and let the Pi check it with its own installed
# fw-update.sh and its own copy of the public key (MCO-80). Then send a changed copy: the Pi must refuse it.
# Checks only. deploy/install-firmware-on-pi.sh installs.
# Env: TARGET_RELEASE_TAG, plus lib/sil-access.sh env. Run from the repo root.

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate inputs & load SSH access helper
# ------------------------------------------------------------------------------
: "${TARGET_RELEASE_TAG:?}"
IMAGE="firmware_dist/mission-control-fw-${TARGET_RELEASE_TAG}.img"
[ -s "${IMAGE}" ] || { echo "Missing ${IMAGE}" >&2; exit 1; }
# shellcheck source=../lib/sil-access.sh
. "$(dirname "$0")/../lib/sil-access.sh"
FW=/opt/mission-control-fw/bin/fw-update.sh

# ------------------------------------------------------------------------------
# 2. Pre-flight: check SSH & confirm fw-update.sh is installed on the Pi
# ------------------------------------------------------------------------------
rc=0; sil_ssh "test -x ${FW}" || rc=$?
case "${rc}" in   # ssh itself failing gives 255
  0)   ;;
  255) echo "No SSH connection to the Pi. Nothing was checked." >&2; exit 1 ;;
  *)   echo "${FW} is not installed on the Pi (docs/firmware-signing.md, section 4)" >&2; exit 1 ;;
esac

# ------------------------------------------------------------------------------
# 3. Create a safe remote temp dir & upload the signed image
#    Validate REMOTE before registering it in the EXIT cleanup trap.
# ------------------------------------------------------------------------------
REMOTE="$(sil_ssh 'mktemp -d')"
[[ "${REMOTE}" =~ ^/tmp/[A-Za-z0-9._-]+$ ]] || { echo "Unexpected temp dir on the Pi: ${REMOTE}" >&2; exit 1; }
trap 'sil_ssh "rm -rf ${REMOTE}" || true; sil_access_cleanup' EXIT
sil_scp "${IMAGE}" "${REMOTE}/good.img"

# ------------------------------------------------------------------------------
# 4. Verify the signed image using the Pi's own script, trust anchor & board
# ------------------------------------------------------------------------------
echo "=== ON THE PI: $(sil_ssh "uname -nm; tr '\\0' ' ' < /proc/device-tree/model" | tr '\n' ' ') ==="
sil_ssh "${FW} verify ${REMOTE}/good.img"

# ------------------------------------------------------------------------------
# 5. Negative control: append one byte and confirm the Pi refuses it
# ------------------------------------------------------------------------------
echo "--> Negative control: the same image with one added byte"
sil_ssh "cp ${REMOTE}/good.img ${REMOTE}/bad.img && printf x >> ${REMOTE}/bad.img"
rc=0; out="$(sil_ssh "${FW} verify ${REMOTE}/bad.img" 2>&1)" || rc=$?
echo "${out}"
# rc 1 + REFUSED: a real refusal, not a lost SSH connection (255)
if [ "${rc}" -ne 1 ] || [[ "${out}" != *REFUSED:* ]]; then echo "TAMPER TEST FAILED on the Pi (exit ${rc})" >&2; exit 1; fi
echo "VERIFIED ON THE PI: signed image accepted, changed image refused"