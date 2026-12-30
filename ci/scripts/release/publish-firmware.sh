#!/usr/bin/env bash
# Sign the firmware image in Vault, prove that changed copies are refused, upload it and its SBOM to Nexus
# (MCO-80, MCO-90). Needs firmware_dist/<name>.{header,payload,img.cdx.json} from ci/scripts/build/firmware-image.sh.
# Env: TARGET_RELEASE_TAG CI_TOOL BUILD_NUMBER NEXUS_RAW_BASE NEXUS_USER NEXUS_PASS   required
#      VAULT_ADDR VAULT_ID_TOKEN VAULT_CACERT       for the Vault login
#      FIRMWARE_ROOT_CERT                           default ci/keys/firmware-root.crt
#      FIRMWARE_PUBLIC_KEY                          default ci/keys/firmware.pub
# The root certificate in Git is the switch (MCO-97): if it exists, the image is signed with a short-lived
# certificate; if not, with the key "firmware" in Vault as before.

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate required env vars & load Nexus CA config
# ------------------------------------------------------------------------------
: "${TARGET_RELEASE_TAG:?}" "${CI_TOOL:?}" "${BUILD_NUMBER:?}" "${NEXUS_RAW_BASE:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"
S="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/nexus-ca.sh
. "${S}/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS

ROOT_CERT="${FIRMWARE_ROOT_CERT:-ci/keys/firmware-root.crt}"
NAME="mission-control-fw-${TARGET_RELEASE_TAG}"

# ------------------------------------------------------------------------------
# 2. Choose signing mode (root cert in Git acts as the feature switch)
# ------------------------------------------------------------------------------
if [ -e "${ROOT_CERT}" ]; then
  echo "=== FIRMWARE: SIGN (10-minute certificate from Vault, trusted timestamp) ==="
  ANCHOR="${ROOT_CERT}"; SIGN=sign-firmware-x509.sh; export VAULT_ROLE=mission-control-firmware
else
  echo "=== FIRMWARE: SIGN (Ed25519 key 'firmware' in Vault) ==="
  ANCHOR="${FIRMWARE_PUBLIC_KEY:-ci/keys/firmware.pub}"; SIGN=sign-firmware.sh
fi

# ------------------------------------------------------------------------------
# 3. Sign in Vault, assemble .img, then drop tokens immediately
#    firmware-image.sh only creates the three unsigned pieces (${NAME}.header,
#    ${NAME}.payload, ${NAME}.img.cdx.json). The signing script takes that
#    .header, signs it in Vault, and combines 2 X.509 DER certificates (leaf + intermediate)
#    + signature + RFC 3161 trusted timestamp + header + payload into the final firmware_dist/${NAME}.img 
#    (verified and uploaded in steps 4 & 5).
# ------------------------------------------------------------------------------
VAULT_TOKEN="$("${S}/auth/vault-login.sh")"
VAULT_TOKEN="${VAULT_TOKEN}" "${S}/sign/${SIGN}" "firmware_dist/${NAME}.header"
unset VAULT_TOKEN VAULT_ID_TOKEN

# ------------------------------------------------------------------------------
# 4. Verify signature/SBOM & prove tampered copies are rejected
# ------------------------------------------------------------------------------
"${S}/verify/verify-firmware-sbom.sh" "firmware_dist/${NAME}.img" "firmware_dist/${NAME}.img.cdx.json" "${ANCHOR}"
"${S}/verify/tamper-test-firmware.sh" "firmware_dist/${NAME}.img" "firmware_dist/${NAME}.img.cdx.json" "${ANCHOR}"

# ------------------------------------------------------------------------------
# 5. Upload to Nexus (credentials via temp 0600 curl config, SBOM first)
# ------------------------------------------------------------------------------
CURL_CONF="$(mktemp)"; chmod 600 "${CURL_CONF}"; trap 'rm -f "${CURL_CONF}"' EXIT
printf 'user = "%s:%s"\ncacert = "%s"\n' "${NEXUS_USER}" "${NEXUS_PASS}" "${NEXUS_CACERT}" > "${CURL_CONF}"   # not on argv

URL="${NEXUS_RAW_BASE}/firmware/${CI_TOOL}-${BUILD_NUMBER}"
for f in "${NAME}.img.cdx.json" "${NAME}.img"; do   # SBOM first: no image in Nexus without one
  curl -sS -f -K "${CURL_CONF}" --upload-file "firmware_dist/${f}" "${URL}/${f}"
  echo "--> Uploaded ${URL}/${f}"
done