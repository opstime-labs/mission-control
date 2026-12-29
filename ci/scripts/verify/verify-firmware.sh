#!/usr/bin/env bash
# Verify a firmware image off the device, with the same script the Pi runs (infra/firmware/fw-update.sh).
# There is no Pi here, so the board name it checks against comes from firmware.conf: this proves signature,
# hash and format. The real board check happens on the Pi.
# Note: Runs OFF the device (CI or local). For the real Pi check, see verify-firmware-on-pi.sh
# Usage: verify-firmware.sh <image> <trust anchor>
#        a public key: the image must be signed with that key
#        a root certificate (MCO-97): the image must be signed with a certificate that leads to it, and carry a
#        timestamp that leads to FIRMWARE_TSA_ROOT (default ci/keys/timestamp-root.crt)

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate arguments & load shared helpers/config
# ------------------------------------------------------------------------------
IMAGE="${1:?usage: verify-firmware.sh <image> <public key or root certificate>}"; ANCHOR="${2:?missing trust anchor}"
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"; FW="${REPO}/infra/firmware"
# shellcheck source=../lib/firmware-x509.sh
. "${REPO}/ci/scripts/lib/firmware-x509.sh"
# shellcheck source=../../../infra/firmware/firmware.conf
. "${FW}/firmware.conf"

# ------------------------------------------------------------------------------
# 2. Prepare temp workspace & simulated device-tree compatible file
#    There is no Pi device tree in CI, so use FW_COMPATIBLE from firmware.conf.
# ------------------------------------------------------------------------------
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
printf '%s\0' "${FW_COMPATIBLE}" > "${WORK}/compatible"

# ------------------------------------------------------------------------------
# 3. Set trust anchor (both paths are always set to block host leakage)
#    Pointing the unused path to ${WORK}/none ensures nothing installed on this
#    machine can change the verification result.
# ------------------------------------------------------------------------------
if is_certificate "${ANCHOR}"; then export FW_ROOT_CA="${ANCHOR}" FW_PUBKEY="${WORK}/none"
else export FW_ROOT_CA="${WORK}/none" FW_PUBKEY="${ANCHOR}"; fi

# ------------------------------------------------------------------------------
# 4. Run the same verify command the Raspberry Pi executes
# ------------------------------------------------------------------------------
export FW_TSA_ROOT="${FIRMWARE_TSA_ROOT:-${REPO}/ci/keys/timestamp-root.crt}" FW_DT_COMPATIBLE="${WORK}/compatible" FW_STATE="${WORK}"
"${FW}/fw-update.sh" verify "${IMAGE}"