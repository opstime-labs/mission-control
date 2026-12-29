#!/usr/bin/env bash
# Send the signed firmware image to the Raspberry Pi and let the Pi install it (MCO-98). The Pi decides: its own
# fw-update.sh makes every check again on a root-only copy, runs the self-test, and only then switches.
# deployer may run exactly one command as root for this: infra/firmware/sudoers.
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
# 2. Pre-flight: check SSH, fw-update.sh status & least-privilege sudoers rule
# ------------------------------------------------------------------------------
rc=0; before="$(sil_ssh "${FW} status")" || rc=$?
case "${rc}" in   # ssh itself failing gives 255
  0)   ;;
  255) echo "No SSH connection to the Pi. Nothing was changed." >&2; exit 1 ;;
  *)   echo "${FW} does not work on the Pi (docs/firmware-signing.md, section 8)" >&2; exit 1 ;;
esac
echo "=== BEFORE ==="; echo "${before}"

sil_ssh "sudo -n -l ${FW} install - >/dev/null 2>&1" \
  || { echo "deployer may not install firmware on the Pi yet (docs/firmware-signing.md, section 9)" >&2; exit 1; }

# ------------------------------------------------------------------------------
# 3. Stream signed image to the Pi's stdin & run its own verifier/installer
# ------------------------------------------------------------------------------
echo "=== ON THE PI: install ${TARGET_RELEASE_TAG} ==="
rc=0; sil_ssh "sudo -n ${FW} install -" < "${IMAGE}" || rc=$?

# ------------------------------------------------------------------------------
# 4. Always read back active state & run the live self-test
#    After a lost connection, the exit code alone does not say what is active.
# ------------------------------------------------------------------------------
after="$(sil_ssh "${FW} status")" || { echo "Can't read the state of the Pi. Check it there: ${FW} status" >&2; exit 1; }
echo "=== AFTER ==="; echo "${after}"
[ "${rc}" -eq 0 ] || { echo "INSTALL FAILED (exit ${rc})" >&2; exit 1; }
grep -Fxq "installed: releases/${TARGET_RELEASE_TAG}" <<< "${after}" || { echo "The Pi does not run ${TARGET_RELEASE_TAG}" >&2; exit 1; }
sil_ssh "/opt/mission-control-fw/current/bin/sensor-selftest"
echo "INSTALLED ON THE PI: ${TARGET_RELEASE_TAG}"