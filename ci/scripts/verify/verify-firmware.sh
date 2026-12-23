#!/usr/bin/env bash
# Verify a firmware image off the device, with the same script the Pi runs (infra/firmware/fw-update.sh).
# There is no Pi here, so the board name it checks against comes from firmware.conf: this proves signature,
# hash and format. The real board check happens on the Pi.
# Usage: verify-firmware.sh <image> <public-key.pem>
set -euo pipefail
IMAGE="${1:?usage: verify-firmware.sh <image> <pubkey>}"; PUB="${2:?missing public key}"
FW="$(cd "$(dirname "$0")/../../.." && pwd)/infra/firmware"
# shellcheck source=../../../infra/firmware/firmware.conf
. "${FW}/firmware.conf"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
printf '%s\0' "${FW_COMPATIBLE}" > "${WORK}/compatible"
FW_PUBKEY="${PUB}" FW_DT_COMPATIBLE="${WORK}/compatible" FW_STATE="${WORK}" "${FW}/fw-update.sh" verify "${IMAGE}"
