#!/usr/bin/env bash
# ==============================================================================
# STAGE 3: Package & Publish Raw Release Binaries
# ==============================================================================
# Package publish_raw/ as a tarball + SHA-256 manifest and upload both to the
# Nexus raw feed.
# Also (MCO-55): a CycloneDX SBOM of the release contents (<tarball>.cdx.json)
# and build provenance (<tarball>.provenance.json: in-toto Statement, SLSA v1
# predicate: tarball SHA-256, git commit, builder image digest, CI run,
# SBOM SHA-256).
# With SIGN_WITH_VAULT=true (GitLab, GitHub, Azure: needs the job's OIDC token),
# Vault signs the checksum manifest AND the provenance, both are self-checked
# against the pinned public key, and the .sig files are uploaded too. The SBOM
# is covered by the provenance signature (by SHA-256).
#
# Env:
#   CI_TOOL TARGET_RELEASE_TAG BUILD_NUMBER NEXUS_RAW_BASE NEXUS_USER NEXUS_PASS   required
#   (CI_TOOL = gitlab|github|azdo|jenkins: each tool numbers builds on its own, so the upload
#    path is sensor-gateway/<tool>-<build number> to keep tools from overwriting each other)
#   SIGN_WITH_VAULT      true|false (default false)
#   VAULT_ADDR VAULT_ID_TOKEN VAULT_CACERT RELEASE_BLOB_PUBLIC_KEY          when SIGN_WITH_VAULT=true
#   VAULT_AUTH_PATH      jwt-gitlab (default) | jwt-github
#   RAW_ENV_FILE         default raw.env (gets RAW_ARTIFACT_URL)
#   DOTNET_BUILDER_IMAGE pinned builder (repo:tag@sha256:...), recorded in the provenance
#   HOST_WORKSPACE       repo path as the Docker host sees it (Jenkins DooD; for the SBOM's Trivy)
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate required inputs & normalize paths
# ------------------------------------------------------------------------------
: "${CI_TOOL:?}" "${TARGET_RELEASE_TAG:?}" "${BUILD_NUMBER:?}" "${NEXUS_RAW_BASE:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}"

SIGN="$(printf %s "${SIGN_WITH_VAULT:-false}" | tr '[:upper:]' '[:lower:]')"
ROOT="$PWD"

# Paths may be repo-relative (GitHub env): make them absolute before the `cd` below.
abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$ROOT" "$1" ;; esac; }
[ -n "${VAULT_CACERT:-}" ] && VAULT_CACERT="$(abs "$VAULT_CACERT")" && export VAULT_CACERT
[ -n "${RELEASE_BLOB_PUBLIC_KEY:-}" ] && RELEASE_BLOB_PUBLIC_KEY="$(abs "$RELEASE_BLOB_PUBLIC_KEY")"

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"

# shellcheck source=../lib/nexus-ca.sh
. "$SCRIPTS/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS

RAW_ENV_FILE="${RAW_ENV_FILE:-$ROOT/raw.env}"

# Fail fast if Stage 2 build output is missing.
[ -d "$ROOT/publish_raw" ] || { echo "publish_raw/ missing: stage 2 output not available" >&2; exit 1; }

# ------------------------------------------------------------------------------
# 2. Package the release tarball
# ------------------------------------------------------------------------------
echo "=== [STAGE 3] PACKAGING RAW RELEASE BINARIES ==="

RELEASE_DIR="$ROOT/release_dist"
mkdir -p "$RELEASE_DIR"

ARTIFACT_NAME="mission-control-api-${TARGET_RELEASE_TAG}.tar.gz"
CHECKSUM_NAME="${ARTIFACT_NAME}.sha256"
SBOM_NAME="${ARTIFACT_NAME}.cdx.json"
PROV_NAME="${ARTIFACT_NAME}.provenance.json"

tar -czf "$RELEASE_DIR/$ARTIFACT_NAME" -C "$ROOT/publish_raw" .

# ------------------------------------------------------------------------------
# 3. Collect CI & Git metadata for provenance
# ------------------------------------------------------------------------------
# What this run is, in each tool's own words (for the provenance). No credentials: a git remote
# URL can carry a CI token, so it is only a fallback and its user-info part is stripped.
git_remote() { git remote get-url origin 2>/dev/null | sed -E 's#://[^/@]*@#://#'; }

case "$CI_TOOL" in
  gitlab)  REPO_URL="${CI_PROJECT_URL:-}"; RUN_URL="${CI_PIPELINE_URL:-}"; GIT_REF="${CI_COMMIT_REF_NAME:-}" ;;
  github)  REPO_URL="${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}"
           RUN_URL="${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"; GIT_REF="${GITHUB_REF:-}" ;;
  azdo)    REPO_URL="${BUILD_REPOSITORY_URI:-}"
           RUN_URL="${SYSTEM_COLLECTIONURI:-}${SYSTEM_TEAMPROJECT:-}/_build/results?buildId=${BUILD_BUILDID:-}"; GIT_REF="${BUILD_SOURCEBRANCH:-}" ;;
  jenkins) REPO_URL="${GIT_URL:-}"; RUN_URL="${BUILD_URL:-}"; GIT_REF="${CURRENT_BRANCH:-${GIT_BRANCH:-}}" ;;
esac

REPO_URL="${REPO_URL:-$(git_remote)}"; RUN_URL="${RUN_URL:-local:${BUILD_NUMBER}}"
GIT_REF="${GIT_REF:-$(git rev-parse --abbrev-ref HEAD)}"
GIT_COMMIT="$(git rev-parse HEAD)"

export CI_TOOL REPO_URL RUN_URL GIT_REF GIT_COMMIT
DOTNET_BUILDER_IMAGE="${DOTNET_BUILDER_IMAGE:-}"

# ------------------------------------------------------------------------------
# 4. Generate SBOM, build provenance, and SHA-256 checksum manifest
# ------------------------------------------------------------------------------
echo "--> SBOM of the release contents + build provenance (MCO-55)"

# Pass a 12-char short SHA for the SBOM script; full SHA stays exported for provenance.
GIT_COMMIT="${GIT_COMMIT:0:12}" "$SCRIPTS/sbom/sbom-raw.sh" publish_raw "$RELEASE_DIR/$SBOM_NAME"

# Run Python in isolated mode (-I) so local files cannot hijack imports.
python3 -I "$SCRIPTS/lib/make_provenance.py" "$RELEASE_DIR/$ARTIFACT_NAME" "$RELEASE_DIR/$SBOM_NAME" "$RELEASE_DIR/$PROV_NAME"

cd "$RELEASE_DIR"
sha256sum "$ARTIFACT_NAME" > "$CHECKSUM_NAME"
FILES=("$ARTIFACT_NAME" "$CHECKSUM_NAME" "$SBOM_NAME" "$PROV_NAME")

# ------------------------------------------------------------------------------
# 5. Sign metadata in Vault & self-verify before upload (optional)
# ------------------------------------------------------------------------------
if [ "$SIGN" = "true" ]; then
  # Vault signs the small manifest, not the tarball (Vault rejects JSON over 1 MiB);
  # the manifest binds file name + SHA-256.
  : "${RELEASE_BLOB_PUBLIC_KEY:?}"

  echo "--> Signing checksum manifest in Vault (Ed25519, key never leaves Vault)..."
  VAULT_TOKEN="$("$SCRIPTS/auth/vault-login.sh")"
  VAULT_TOKEN="$VAULT_TOKEN" "$SCRIPTS/sign/vault-sign-blob.sh" "$CHECKSUM_NAME"
  VAULT_TOKEN="$VAULT_TOKEN" "$SCRIPTS/sign/vault-sign-blob.sh" "$PROV_NAME"

  # Clear sensitive tokens immediately after signing.
  unset VAULT_TOKEN VAULT_ID_TOKEN

  echo "--> Self-check against the pinned public key before upload"
  "$SCRIPTS/verify/verify-release.sh" "$ARTIFACT_NAME" "$CHECKSUM_NAME" "$CHECKSUM_NAME.sig" "$RELEASE_BLOB_PUBLIC_KEY"
  "$SCRIPTS/verify/verify-release-provenance.sh" "$ARTIFACT_NAME" "$SBOM_NAME" "$PROV_NAME" "$PROV_NAME.sig" "$RELEASE_BLOB_PUBLIC_KEY"

  FILES+=("$CHECKSUM_NAME.sig" "$PROV_NAME.sig")
fi

# ------------------------------------------------------------------------------
# 6. Upload artifacts to Nexus
# ------------------------------------------------------------------------------
# Credentials go in a 600 config file, never on the curl command line (visible in ps / /proc).
CURL_CONF="$(mktemp)"; chmod 600 "$CURL_CONF"
trap 'rm -f "$CURL_CONF"' EXIT
printf 'user = "%s:%s"\ncacert = "%s"\n' "$NEXUS_USER" "$NEXUS_PASS" "$NEXUS_CACERT" > "$CURL_CONF"

UPLOAD_URL="${NEXUS_RAW_BASE}/sensor-gateway/${CI_TOOL}-${BUILD_NUMBER}"

for f in "${FILES[@]}"; do
  echo "--> Uploading ${f} to ${UPLOAD_URL}/"
  curl -sS -f -K "$CURL_CONF" --upload-file "$f" "${UPLOAD_URL}/${f}"
done

# Write the final tarball URL for downstream CI stages.
echo "RAW_ARTIFACT_URL=${UPLOAD_URL}/${ARTIFACT_NAME}" > "$RAW_ENV_FILE"