#!/usr/bin/env bash
# Evidence bundle (MCO-65): ONE zip per release with everything an auditor asks for, signed and
# stored in Nexus next to the raw release. Runs in the audit summary job, after
# release-report.sh summary has written release-report/evidence.json.
#
#   evidence-bundle.sh [name[=path] ...]
#
# Each argument is a report folder to include as reports/<name>/ (path defaults to name). CI tools
# that download artifacts into other folders map them, e.g. secret-scan=ci-artifacts/secret-scan-report.
# Default: secret-scan iac-scan vuln-scan lint-scan licence-scan image-scan native-scan
#          TestResults sbom dast-reports
# A folder that is absent or empty is NOT an error: MANIFEST.txt lists it as "not present" (the job
# was off, skipped or failed before it wrote a report), so the bundle shows gaps instead of hiding them.
#
# Bundle layout (mission-control-evidence-<release>.zip):
#   evidence/evidence.json  evidence/summary.txt     run, Jira key, full SHA, image digest, gates
#   evidence/raw-release/*                           raw release manifest + SBOM + provenance (+ .sig),
#                                                    downloaded from Nexus (what was really published)
#   evidence/reports/<name>/...                      scan reports, test results, image SBOMs, DAST
#   evidence/MANIFEST.txt                            what is in, what is missing, signing status
#   evidence/index.html                              the same as one page: run, gates, reports linked
#                                                    (open after unzipping; loads nothing external)
#   evidence/SHA256SUMS                              SHA-256 of every file above
# Also, for viewing in the CI tool (not signed: the zip is the record): release-report/evidence-summary.md
# and, with EVIDENCE_VIEW_COPY=true, release-report/evidence/ (the bundle unzipped, index.html at its top).
# Next to the zip: <zip>.sha256 (one line) and, when signed, <zip>.sha256.sig. Vault signs the
# small manifest, not the zip (same SHA256SUMS pattern as the raw release; Vault caps input at 1 MiB).
# Check it with ci/scripts/verify/verify-evidence-bundle.sh.
#
# Env:
#   TARGET_RELEASE_TAG RUN_ID CI_TOOL         name the bundle and the Nexus folder (as release-report.sh)
#   REPORT_DIR           release-report.sh output (default release-report); the bundle goes here too
#   RAW_ARTIFACT_URL     Nexus URL of the raw tarball: the bundle is uploaded to the same folder
#   NEXUS_RAW_BASE NEXUS_USER NEXUS_PASS      upload (skipped with a warning if any is missing)
#   SIGN_WITH_VAULT      true|false (default false)
#   EVIDENCE_VIEW_COPY   true|false (default false): also keep release-report/evidence/ unzipped (GitLab)
#   VAULT_ADDR VAULT_ID_TOKEN VAULT_CACERT VAULT_AUTH_PATH RELEASE_BLOB_PUBLIC_KEY   when signing
# Exit: non-zero if the bundle cannot be built, signed (when asked) or uploaded: evidence that was
# not stored is a failed audit record, so the job says so.
set -euo pipefail
ROOT="$PWD"
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/nexus-ca.sh
. "$SCRIPTS/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$ROOT" "$1" ;; esac; }
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
unset_macro() { case "${1:-}" in '$('*) printf '' ;; *) printf '%s' "${1:-}" ;; esac; }   # Azure $(VAR) literal
RAW_ARTIFACT_URL="$(unset_macro "${RAW_ARTIFACT_URL:-}")"
REPORT_DIR="$(abs "${REPORT_DIR:-release-report}")"
SIGN="$(printf %s "${SIGN_WITH_VAULT:-false}" | tr '[:upper:]' '[:lower:]')"
[ -n "${VAULT_CACERT:-}" ] && VAULT_CACERT="$(abs "$VAULT_CACERT")" && export VAULT_CACERT
[ -n "${RELEASE_BLOB_PUBLIC_KEY:-}" ] && RELEASE_BLOB_PUBLIC_KEY="$(abs "$RELEASE_BLOB_PUBLIC_KEY")"
[ -s "$REPORT_DIR/evidence.json" ] || { echo "No $REPORT_DIR/evidence.json: run release-report.sh summary first" >&2; exit 2; }

if [ "$#" -eq 0 ]; then
  set -- secret-scan iac-scan vuln-scan lint-scan licence-scan image-scan native-scan TestResults sbom dast-reports
fi
RELEASE="${TARGET_RELEASE_TAG:-run-${RUN_ID:-local}}"
ZIP_NAME="mission-control-evidence-${RELEASE}.zip"
WORK="$(mktemp -d)"; CURL_CONF="$(mktemp)"; chmod 600 "$CURL_CONF"
trap 'rm -rf "$WORK" "$CURL_CONF"' EXIT INT TERM
STAGE="$WORK/evidence"
mkdir -p "$STAGE/reports" "$STAGE/raw-release"
HAVE_NEXUS=no
if [ -n "${NEXUS_USER:-}" ] && [ -n "${NEXUS_PASS:-}" ]; then
  printf 'user = "%s:%s"\ncacert = "%s"\n' "$NEXUS_USER" "$NEXUS_PASS" "$NEXUS_CACERT" > "$CURL_CONF"   # never on the curl command line
  HAVE_NEXUS=yes
fi

echo "=== [AUDIT] EVIDENCE BUNDLE ${ZIP_NAME} ==="
INCLUDED=(); MISSING=()
cp "$REPORT_DIR/evidence.json" "$STAGE/evidence.json"
[ -s "$REPORT_DIR/summary.txt" ] && cp "$REPORT_DIR/summary.txt" "$STAGE/summary.txt"

for arg in "$@"; do
  name="${arg%%=*}"; src="${arg#*=}"
  case "$name" in ''|*/*|.|..) echo "Bad report name: '$arg' (use name or name=path)" >&2; exit 2 ;; esac
  src="$(abs "$src")"
  if [ -d "$src" ] && [ -n "$(find "$src" -type f -print -quit)" ]; then
    mkdir -p "$STAGE/reports/$name"
    cp -R "$src/." "$STAGE/reports/$name/"
    INCLUDED+=("reports/$name ($(find "$src" -type f | wc -l) files)")
  else
    MISSING+=("reports/$name: not present (job off, skipped, or failed before writing a report)")
  fi
done

# The raw release files as PUBLISHED, fetched from Nexus (not a local copy that may differ).
if [ -n "$RAW_ARTIFACT_URL" ] && [ "$HAVE_NEXUS" = yes ]; then
  REL="$(basename "$RAW_ARTIFACT_URL")"
  for ext in .sha256 .sha256.sig .cdx.json .provenance.json .provenance.json.sig; do
    if curl -sS -f -K "$CURL_CONF" -o "$STAGE/raw-release/${REL}${ext}" "${RAW_ARTIFACT_URL}${ext}"; then
      INCLUDED+=("raw-release/${REL}${ext}")
    else
      rm -f "$STAGE/raw-release/${REL}${ext}"
      MISSING+=("raw-release/${REL}${ext}: not in Nexus (unsigned branch, or not published)")
    fi
  done
else
  MISSING+=("raw-release: no RAW_ARTIFACT_URL or no Nexus credentials (raw release not published in this run)")
fi
rmdir "$STAGE/raw-release" 2>/dev/null || true

if [ "$SIGN" = "true" ]; then SIGNING="Ed25519, Vault transit key release-blob, over ${ZIP_NAME}.sha256"
else SIGNING="NONE: this run does not sign (SIGN_WITH_VAULT=${SIGN}); the checksum alone proves integrity, not origin"; fi
{
  echo "Mission Control release evidence bundle (MCO-65)"
  echo "Release: ${RELEASE}   CI: ${CI_TOOL:-?} run ${RUN_ID:-?}"
  echo "Signature: ${SIGNING}"
  echo
  echo "Included:"
  echo "  evidence.json (run, Jira key, full commit SHA, image digest, pipeline URL, gate results)"
  echo "  index.html (open after unzipping: run, gates and every report on one page)"
  [ -s "$STAGE/summary.txt" ] && echo "  summary.txt (the Jira audit comment)"
  for i in "${INCLUDED[@]}"; do echo "  $i"; done
  echo
  echo "Not present:"
  if [ "${#MISSING[@]}" -eq 0 ]; then echo "  (nothing)"; else for m in "${MISSING[@]}"; do echo "  $m"; done; fi
  echo
  echo "Check: verify-evidence-bundle.sh <zip> <zip>.sha256 <zip>.sha256.sig ci/keys/release-blob.pub"
} > "$STAGE/MANIFEST.txt"

# index.html: one page per release (run, gates, every report linked or listed as missing).
: > "$WORK/missing.tsv"
for m in ${MISSING[@]+"${MISSING[@]}"}; do printf '%s\t%s\n' "${m%%: *}" "${m#*: }" >> "$WORK/missing.tsv"; done
python3 -I "$SCRIPTS/lib/evidence_index.py" "$STAGE" "$WORK/missing.tsv" "$SIGNING" "$WORK/evidence-summary.md"

( cd "$STAGE" && find . -type f -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > "$WORK/SHA256SUMS" ) && mv "$WORK/SHA256SUMS" "$STAGE/SHA256SUMS"

# Reproducible zip: sorted entries, fixed timestamps and modes, so the same inputs give the same hash.
python3 -I - "$WORK" "$REPORT_DIR/$ZIP_NAME" <<'PY'
import os, sys, zipfile
base, out = sys.argv[1], sys.argv[2]
paths = []
for d, _, files in os.walk(os.path.join(base, "evidence")):
    paths += [os.path.join(d, f) for f in files]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for p in sorted(paths):
        info = zipfile.ZipInfo(os.path.relpath(p, base), date_time=(1980, 1, 1, 0, 0, 0))
        info.external_attr = 0o644 << 16
        info.compress_type = zipfile.ZIP_DEFLATED
        with open(p, "rb") as f:
            z.writestr(info, f.read())
PY

# Viewing copies; the zip is the signed record. A Markdown summary for run pages (GitHub job
# summary, Azure run summary), and with EVIDENCE_VIEW_COPY=true the bundle unzipped for an artifact
# browser that opens HTML (GitLab with Pages). Elsewhere it would only duplicate the zip.
rm -rf "$REPORT_DIR/evidence"
if [ "$(printf %s "${EVIDENCE_VIEW_COPY:-false}" | tr '[:upper:]' '[:lower:]')" = "true" ]; then
  cp -R "$STAGE" "$REPORT_DIR/evidence"
fi
cp "$WORK/evidence-summary.md" "$REPORT_DIR/evidence-summary.md"

cd "$REPORT_DIR"
sha256sum "$ZIP_NAME" > "$ZIP_NAME.sha256"
FILES=("$ZIP_NAME" "$ZIP_NAME.sha256")
echo "--> Built $REPORT_DIR/$ZIP_NAME ($(stat -c %s "$ZIP_NAME") bytes, sha256 $(cut -c1-16 "$ZIP_NAME.sha256")...)"
cat "$STAGE/MANIFEST.txt"

if [ "$SIGN" = "true" ]; then
  : "${RELEASE_BLOB_PUBLIC_KEY:?RELEASE_BLOB_PUBLIC_KEY is needed to self-check the signature}"
  echo "--> Signing ${ZIP_NAME}.sha256 in Vault (key never leaves Vault)"
  VAULT_TOKEN="$("$SCRIPTS/auth/vault-login.sh")"
  VAULT_TOKEN="$VAULT_TOKEN" "$SCRIPTS/sign/vault-sign-blob.sh" "$ZIP_NAME.sha256"
  unset VAULT_TOKEN VAULT_ID_TOKEN
  "$SCRIPTS/verify/verify-evidence-bundle.sh" "$ZIP_NAME" "$ZIP_NAME.sha256" "$ZIP_NAME.sha256.sig" "$RELEASE_BLOB_PUBLIC_KEY"
  FILES+=("$ZIP_NAME.sha256.sig")
fi

if [ "$HAVE_NEXUS" != yes ] || [ -z "${NEXUS_RAW_BASE:-}${RAW_ARTIFACT_URL}" ]; then
  echo "[WARNING] No Nexus credentials/URL: bundle kept as a CI artifact only, NOT uploaded." >&2
  exit 0
fi
if [ -n "$RAW_ARTIFACT_URL" ]; then
  UPLOAD_URL="$(dirname "$RAW_ARTIFACT_URL")"   # same folder as the raw release it describes
else
  # No raw release this run: same folder scheme as publish-raw.sh (<tool>-<build number>).
  case "$(printf %s "${CI_TOOL:-}" | tr '[:upper:]' '[:lower:]')" in
    gitlab) T=gitlab ;; github) T=github ;; azure*|azdo) T=azdo ;; jenkins) T=jenkins ;; *) T=local ;;
  esac
  UPLOAD_URL="${NEXUS_RAW_BASE}/sensor-gateway/${T}-${RUN_ID:?RUN_ID is needed for the upload path}"
fi
for f in "${FILES[@]}"; do
  echo "--> Uploading ${f} to ${UPLOAD_URL}/"
  curl -sS -f -K "$CURL_CONF" --upload-file "$f" "${UPLOAD_URL}/${f}"
done
echo "EVIDENCE_BUNDLE_URL=${UPLOAD_URL}/${ZIP_NAME}" | tee "$REPORT_DIR/bundle.env"
printf '\nBundle in Nexus: %s\n' "${UPLOAD_URL}/${ZIP_NAME}" >> "$REPORT_DIR/evidence-summary.md"
