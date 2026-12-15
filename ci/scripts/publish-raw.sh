#!/usr/bin/env bash
# STAGE 3: package publish_raw/ as a tarball + SHA-256 manifest and upload both to the Nexus raw feed.
# With SIGN_WITH_VAULT=true (GitLab and GitHub: needs the job's OIDC token), Vault signs the manifest,
# the signature is self-checked against the pinned public key, and the .sig is uploaded too.
#
# Env:
#   CI_TOOL TARGET_RELEASE_TAG BUILD_NUMBER NEXUS_RAW_BASE NEXUS_USER NEXUS_PASS   required
#   (CI_TOOL = gitlab|github|azdo|jenkins: each tool numbers builds on its own, so the upload
#    path is sensor-gateway/<tool>-<build number> to keep tools from overwriting each other)
#   SIGN_WITH_VAULT      true|false (default false)
#   VAULT_ADDR VAULT_ID_TOKEN VAULT_CACERT RELEASE_BLOB_PUBLIC_KEY          when SIGN_WITH_VAULT=true
#   VAULT_AUTH_PATH      jwt-gitlab (default) | jwt-github
#   RAW_ENV_FILE         default raw.env (gets RAW_ARTIFACT_URL)
set -euo pipefail
: "${CI_TOOL:?}" "${TARGET_RELEASE_TAG:?}" "${BUILD_NUMBER:?}" "${NEXUS_RAW_BASE:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"
SIGN="$(printf %s "${SIGN_WITH_VAULT:-false}" | tr '[:upper:]' '[:lower:]')"
ROOT="$PWD"
# Paths may be repo-relative (GitHub env): make them absolute before the `cd` below.
abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$ROOT" "$1" ;; esac; }
[ -n "${VAULT_CACERT:-}" ] && VAULT_CACERT="$(abs "$VAULT_CACERT")" && export VAULT_CACERT
[ -n "${RELEASE_BLOB_PUBLIC_KEY:-}" ] && RELEASE_BLOB_PUBLIC_KEY="$(abs "$RELEASE_BLOB_PUBLIC_KEY")"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
RAW_ENV_FILE="${RAW_ENV_FILE:-$ROOT/raw.env}"
[ -d "$ROOT/publish_raw" ] || { echo "publish_raw/ missing: stage 2 output not available" >&2; exit 1; }

echo "=== [STAGE 3] PACKAGING RAW RELEASE BINARIES ==="
RELEASE_DIR="$ROOT/release_dist"
mkdir -p "$RELEASE_DIR"
ARTIFACT_NAME="mission-control-api-${TARGET_RELEASE_TAG}.tar.gz"
CHECKSUM_NAME="${ARTIFACT_NAME}.sha256"
tar -czf "$RELEASE_DIR/$ARTIFACT_NAME" -C "$ROOT/publish_raw" .
cd "$RELEASE_DIR"
sha256sum "$ARTIFACT_NAME" > "$CHECKSUM_NAME"
FILES=("$ARTIFACT_NAME" "$CHECKSUM_NAME")

if [ "$SIGN" = "true" ]; then
  # Vault signs the small manifest, not the tarball (Vault rejects JSON over 1 MiB);
  # the manifest binds file name + SHA-256.
  : "${RELEASE_BLOB_PUBLIC_KEY:?}"
  echo "--> Signing checksum manifest in Vault (Ed25519, key never leaves Vault)..."
  VAULT_TOKEN="$("$SCRIPTS/vault-login.sh")"
  VAULT_TOKEN="$VAULT_TOKEN" "$SCRIPTS/vault-sign-blob.sh" "$CHECKSUM_NAME"
  unset VAULT_TOKEN VAULT_ID_TOKEN
  echo "--> Self-check against the pinned public key before upload"
  "$SCRIPTS/verify-release.sh" "$ARTIFACT_NAME" "$CHECKSUM_NAME" "$CHECKSUM_NAME.sig" "$RELEASE_BLOB_PUBLIC_KEY"
  FILES+=("$CHECKSUM_NAME.sig")
fi

# Credentials go in a 600 config file, never on the curl command line (visible in ps / /proc).
CURL_CONF="$(mktemp)"; chmod 600 "$CURL_CONF"
trap 'rm -f "$CURL_CONF"' EXIT
printf 'user = "%s:%s"\n' "$NEXUS_USER" "$NEXUS_PASS" > "$CURL_CONF"
UPLOAD_URL="${NEXUS_RAW_BASE}/sensor-gateway/${CI_TOOL}-${BUILD_NUMBER}"
for f in "${FILES[@]}"; do
  echo "--> Uploading ${f} to ${UPLOAD_URL}/"
  curl -s -f -K "$CURL_CONF" --upload-file "$f" "${UPLOAD_URL}/${f}"
done
echo "RAW_ARTIFACT_URL=${UPLOAD_URL}/${ARTIFACT_NAME}" > "$RAW_ENV_FILE"
