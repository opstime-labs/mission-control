#!/usr/bin/env bash
# Verify-before-deploy gate (fails closed), shared by every CI tool that signs.
# Checks what is IN NEXUS right now, not the local build output:
#   1. the image digest has a valid cosign signature from the pinned key, and a signed
#      CycloneDX SBOM attestation for every platform (verify-sbom.sh)
#   2. if a raw release was published: download tarball + manifest + signature and verify them,
#      then its signed provenance + SBOM (MCO-55), then run the tamper tests (each tampered input
#      must be refused)
# Env: IMAGE_REF (registry/repo@sha256:..., required), RAW_ARTIFACT_URL (optional),
#      COSIGN_PUBLIC_KEY_PATH, RELEASE_BLOB_PUBLIC_KEY, NEXUS_USER, NEXUS_PASS, REGISTRY_HOST
# Exit: 0 = verified, non-zero = refuse to deploy
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/nexus-ca.sh
. "$S/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
: "${COSIGN_PUBLIC_KEY_PATH:?}" "${RELEASE_BLOB_PUBLIC_KEY:?}"
echo "=== VERIFY-BEFORE-DEPLOY ==="
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
case "${RAW_ARTIFACT_URL:-}" in '$('*) RAW_ARTIFACT_URL="";; esac   # Azure leaves an unset $(VAR) literal
[ -n "${IMAGE_REF:-}" ] || { echo "No IMAGE_REF from the container stage: nothing verified, refusing to deploy" >&2; exit 1; }
"$S/verify/verify-image.sh" "${IMAGE_REF}" "${COSIGN_PUBLIC_KEY_PATH}"
"$S/verify/verify-sbom.sh" "${IMAGE_REF}" "${COSIGN_PUBLIC_KEY_PATH}"   # signed SBOM per platform, same key

if [ -z "${RAW_ARTIFACT_URL:-}" ]; then
  echo "--> Raw release not published in this run; image verification only."
  exit 0
fi
WORK="$(mktemp -d)"; CURL_CONF="$(mktemp)"; chmod 600 "${CURL_CONF}"
trap 'rm -rf "${WORK}" "${CURL_CONF}"' EXIT INT TERM
printf 'user = "%s:%s"\ncacert = "%s"\n' "${NEXUS_USER:?}" "${NEXUS_PASS:?}" "${NEXUS_CACERT}" > "${CURL_CONF}"   # not on argv
for f in "" .sha256 .sha256.sig .cdx.json .provenance.json .provenance.json.sig; do
  curl -sS -f -K "${CURL_CONF}" -o "${WORK}/release.tar.gz${f}" "${RAW_ARTIFACT_URL}${f}" \
    || { echo "VERIFY FAILED: cannot download ${RAW_ARTIFACT_URL}${f}" >&2; exit 1; }
done
REL_NAME="$(basename "${RAW_ARTIFACT_URL}")"
"$S/verify/verify-release.sh" "${WORK}/release.tar.gz" "${WORK}/release.tar.gz.sha256" "${WORK}/release.tar.gz.sha256.sig" \
  "${RELEASE_BLOB_PUBLIC_KEY}" "${REL_NAME}"
"$S/verify/verify-release-provenance.sh" "${WORK}/release.tar.gz" "${WORK}/release.tar.gz.cdx.json" \
  "${WORK}/release.tar.gz.provenance.json" "${WORK}/release.tar.gz.provenance.json.sig" "${RELEASE_BLOB_PUBLIC_KEY}" "${REL_NAME}"
echo "--> Negative controls: tampered inputs must be refused"
"$S/verify/tamper-test-release.sh" "${WORK}/release.tar.gz" "${WORK}/release.tar.gz.sha256" "${WORK}/release.tar.gz.sha256.sig" \
  "${RELEASE_BLOB_PUBLIC_KEY}" "${REL_NAME}"
"$S/verify/tamper-test-provenance.sh" "${WORK}/release.tar.gz" "${WORK}/release.tar.gz.cdx.json" \
  "${WORK}/release.tar.gz.provenance.json" "${WORK}/release.tar.gz.provenance.json.sig" "${RELEASE_BLOB_PUBLIC_KEY}" "${REL_NAME}"
echo "VERIFIED: image + raw release + its provenance and SBOM, as stored in Nexus"
