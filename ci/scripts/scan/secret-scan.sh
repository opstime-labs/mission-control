#!/usr/bin/env bash
# Secret scan of the git history with gitleaks, before anything is built. Every CI tool calls this.
#
#   secret-scan.sh      scan every commit reachable from HEAD; fail on any finding not in the baseline
#
# Known false positives (17, all escaped variable references in old Jenkinsfile commits) are in
# ci/gitleaks-baseline.json; see docs/secret-scanning-findings.md. A NEW finding fails the job.
# Output is always --redact: secret values never reach the job log or the report.
#
# Env:
#   GITLEAKS_IMAGE        scanner image (default: pinned in ci/tool-images.conf)
#   GITLEAKS_BASELINE     repo-relative baseline (default ci/gitleaks-baseline.json)
#   SECRET_SCAN_RUNNER    docker (default, CI) | local (use a gitleaks binary on PATH)
#   REPORT_DIR            redacted JSON report goes here (default secret-scan; upload as artifact)
#   HOST_WORKSPACE        repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # GITLEAKS_IMAGE (pinned)
BASELINE="${GITLEAKS_BASELINE:-ci/gitleaks-baseline.json}"
REPORT_DIR="${REPORT_DIR:-secret-scan}"
RUNNER="${SECRET_SCAN_RUNNER:-docker}"

[ -f "${BASELINE}" ] || { echo "Baseline ${BASELINE} not found (run from the repo root)." >&2; exit 2; }
mkdir -p "${REPORT_DIR}"

# A shallow clone hides old commits: say so instead of reporting a clean full-history scan.
COMMITS="$(git rev-list --count HEAD)"
if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
  echo "[WARNING] Shallow clone: only ${COMMITS} commit(s) scanned. Use a full clone (depth 0) for a history scan." >&2
fi
echo "--> [Secret Scan] gitleaks: full history of HEAD, baseline ${BASELINE}"

# --redact is required, not cosmetic: the baseline is redacted, and gitleaks only matches a
# finding to a redacted baseline entry when the scan is redacted too.
ARGS=(git --redact --no-banner --verbose
      --baseline-path "${BASELINE}"
      --report-format json)

case "${RUNNER}" in
  local)
    gitleaks "${ARGS[@]}" --report-path "${REPORT_DIR}/gitleaks-report.json" .
    ;;
  docker)
    # Workspace read-only: the scanner can read history but cannot change the checkout.
    # Run as the CI user so the report is not root-owned; git then needs safe.directory,
    # which the image only sets for root, so pass it through git's env config.
    docker run --rm --network none \
      --user "$(id -u):$(id -g)" \
      -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
      -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
      -v "${HOST_WORKSPACE:-$PWD}/${REPORT_DIR}:/report" \
      -w /workspace \
      "${GITLEAKS_IMAGE}" \
      "${ARGS[@]}" --report-path /report/gitleaks-report.json /workspace
    ;;
  *) echo "SECRET_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
esac
echo "--> Secret scan passed: no findings outside the baseline."
