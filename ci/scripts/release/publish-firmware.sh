#!/usr/bin/env bash
# Sign the firmware image in Vault, prove that changed copies are refused, upload it to Nexus (MCO-80).
# Needs firmware_dist/<name>.{header,payload} from ci/scripts/build/firmware-image.sh.
# Env: TARGET_RELEASE_TAG CI_TOOL BUILD_NUMBER NEXUS_RAW_BASE NEXUS_USER NEXUS_PASS   required
#      VAULT_ADDR VAULT_ID_TOKEN VAULT_CACERT       for the Vault login
#      FIRMWARE_PUBLIC_KEY                          default ci/keys/firmware.pub
set -euo pipefail
: "${TARGET_RELEASE_TAG:?}" "${CI_TOOL:?}" "${BUILD_NUMBER:?}" "${NEXUS_RAW_BASE:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"
S="$(cd "$(dirname "$0")/.." && pwd)"
PUB="${FIRMWARE_PUBLIC_KEY:-ci/keys/firmware.pub}"
NAME="mission-control-fw-${TARGET_RELEASE_TAG}"

echo "=== FIRMWARE: SIGN (Ed25519 key 'firmware' in Vault) ==="
VAULT_TOKEN="$("${S}/auth/vault-login.sh")"
VAULT_TOKEN="${VAULT_TOKEN}" "${S}/sign/sign-firmware.sh" "firmware_dist/${NAME}.header"
unset VAULT_TOKEN VAULT_ID_TOKEN
"${S}/verify/tamper-test-firmware.sh" "firmware_dist/${NAME}.img" "${PUB}"

CURL_CONF="$(mktemp)"; chmod 600 "${CURL_CONF}"; trap 'rm -f "${CURL_CONF}"' EXIT
printf 'user = "%s:%s"\n' "${NEXUS_USER}" "${NEXUS_PASS}" > "${CURL_CONF}"   # not on argv
URL="${NEXUS_RAW_BASE}/firmware/${CI_TOOL}-${BUILD_NUMBER}/${NAME}.img"
curl -s -f -K "${CURL_CONF}" --upload-file "firmware_dist/${NAME}.img" "${URL}"
echo "--> Uploaded ${URL}"
