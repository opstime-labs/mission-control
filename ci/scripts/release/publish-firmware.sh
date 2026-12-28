#!/usr/bin/env bash
# Sign the firmware image in Vault, prove that changed copies are refused, upload it and its SBOM to Nexus
# (MCO-80, MCO-90). Needs firmware_dist/<name>.{header,payload,img.cdx.json} from ci/scripts/build/firmware-image.sh.
# Env: TARGET_RELEASE_TAG CI_TOOL BUILD_NUMBER NEXUS_RAW_BASE NEXUS_USER NEXUS_PASS   required
#      VAULT_ADDR VAULT_ID_TOKEN VAULT_CACERT       for the Vault login
#      FIRMWARE_PUBLIC_KEY                          default ci/keys/firmware.pub
set -euo pipefail
: "${TARGET_RELEASE_TAG:?}" "${CI_TOOL:?}" "${BUILD_NUMBER:?}" "${NEXUS_RAW_BASE:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"
S="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/nexus-ca.sh
. "${S}/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
PUB="${FIRMWARE_PUBLIC_KEY:-ci/keys/firmware.pub}"
NAME="mission-control-fw-${TARGET_RELEASE_TAG}"

echo "=== FIRMWARE: SIGN (Ed25519 key 'firmware' in Vault) ==="
VAULT_TOKEN="$("${S}/auth/vault-login.sh")"
VAULT_TOKEN="${VAULT_TOKEN}" "${S}/sign/sign-firmware.sh" "firmware_dist/${NAME}.header"
unset VAULT_TOKEN VAULT_ID_TOKEN
"${S}/verify/verify-firmware-sbom.sh" "firmware_dist/${NAME}.img" "firmware_dist/${NAME}.img.cdx.json" "${PUB}"
"${S}/verify/tamper-test-firmware.sh" "firmware_dist/${NAME}.img" "firmware_dist/${NAME}.img.cdx.json" "${PUB}"

CURL_CONF="$(mktemp)"; chmod 600 "${CURL_CONF}"; trap 'rm -f "${CURL_CONF}"' EXIT
printf 'user = "%s:%s"\ncacert = "%s"\n' "${NEXUS_USER}" "${NEXUS_PASS}" "${NEXUS_CACERT}" > "${CURL_CONF}"   # not on argv
URL="${NEXUS_RAW_BASE}/firmware/${CI_TOOL}-${BUILD_NUMBER}"
for f in "${NAME}.img.cdx.json" "${NAME}.img"; do   # SBOM first: no image in Nexus without one
  curl -sS -f -K "${CURL_CONF}" --upload-file "firmware_dist/${f}" "${URL}/${f}"
  echo "--> Uploaded ${URL}/${f}"
done
