#!/usr/bin/env bash
# Dependency vulnerability scan (SCA): Trivy "fs" on the NuGet lock files, before anything is
# built. Every CI tool calls this. Fails on HIGH/CRITICAL CVEs that are not accepted in
# .trivyignore.yaml. The built image is scanned again later (scan-image-digest.sh): that
# covers OS packages in the base image, this covers our own NuGet dependencies, earlier.
#
#   vuln-scan.sh
#
# Coverage: every packages.lock.json in the repo (direct AND transitive NuGet packages).
# A project without a lock file is not covered. See docs/vulnerability-scanning.md.
#
# Env:
#   TRIVY_IMAGE        scanner image (default: pinned in ci/tool-images.conf)
#   TRIVY_IGNOREFILE   repo-relative ignore file (default .trivyignore.yaml; accepted CVEs
#                      need a statement and an expiry date)
#   VULN_SCAN_RUNNER   docker (default, CI) | local (use a trivy binary on PATH)
#   REPORT_DIR         reports go here (default vuln-scan; upload as a CI artifact):
#                      vuln-full.json / .txt / .html (all CVEs), vuln-gate.txt (gate result)
#   TRIVY_HTML_TEMPLATE  HTML template path (default /contrib/html.tpl, inside the image)
#   TRIVY_DB_VOLUME    docker volume for the vuln DB (default trivy-db-sca-<ci tool>)
#   HOST_WORKSPACE     repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
IGNOREFILE="${TRIVY_IGNOREFILE:-.trivyignore.yaml}"
RUNNER="${VULN_SCAN_RUNNER:-docker}"
REPORT_DIR="${REPORT_DIR:-vuln-scan}"
HTML_TEMPLATE="${TRIVY_HTML_TEMPLATE:-/contrib/html.tpl}"

# One DB volume per CI tool, and not the image scan's volume: a DB download in one job while
# another job's Trivy reads the same file crashed Trivy (GitLab pipeline #83). Same per-tool
# split as scan-image-digest.sh.
if   [ -n "${GITLAB_CI:-}" ];      then CI_TAG=gitlab
elif [ -n "${GITHUB_ACTIONS:-}" ]; then CI_TAG=github
elif [ -n "${TF_BUILD:-}" ];       then CI_TAG=azure
elif [ -n "${JENKINS_URL:-}" ];    then CI_TAG=jenkins
else                                    CI_TAG=local
fi
DB_VOLUME="${TRIVY_DB_VOLUME:-trivy-db-sca-${CI_TAG}}"

# --cache-backend memory: the scan writes nothing to the DB volume (mounted read-only in docker).
COMMON=(fs --scanners vuln --skip-db-update --cache-backend memory)
mkdir -p "${REPORT_DIR}"

trivy_run() {   # trivy_run <args...>   (paths under /report are the report dir)
  case "${RUNNER}" in
    local)
      local a args=()
      for a in "$@"; do args+=("${a//\/report/${REPORT_DIR}}"); done
      # env -u: Trivy reads TRIVY_IGNOREFILE itself; only the gate pass may apply it.
      env -u TRIVY_IGNOREFILE trivy "${args[@]}"
      ;;
    docker)
      # The scan itself: no network, CI user, read-only repo and read-only DB. It can only
      # read the lock files and write its reports.
      docker run --rm --network none \
        --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -v "${DB_VOLUME}:/cache:ro" \
        -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
        -v "${HOST_WORKSPACE:-$PWD}/${REPORT_DIR}:/report" \
        -w /workspace \
        "${TRIVY_IMAGE}" "$@" --cache-dir /cache
      ;;
    *) echo "VULN_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

# 0. Vulnerability DB: the only step with network. Skipped by Trivy when the DB is fresh.
echo "--> [Vuln Scan 0/2] Update vulnerability DB"
case "${RUNNER}" in
  local)  trivy image --download-db-only --no-progress ;;
  docker) echo "    DB volume: ${DB_VOLUME}"
          docker run --rm -v "${DB_VOLUME}:/cache" "${TRIVY_IMAGE}" \
            image --download-db-only --no-progress --cache-dir /cache ;;
esac

# 1. Full report, every severity, ignore file NOT applied (accepted CVEs stay visible).
#    Never fails the job. JSON, then a text table (printed and saved) and an HTML page.
echo "--> [Vuln Scan 1/2] Full report: all severities, including accepted CVEs (not gating)"
trivy_run "${COMMON[@]}" --exit-code 0 --format json --output /report/vuln-full.json .
trivy_run convert --scanners vuln --format table --output /report/vuln-full.txt /report/vuln-full.json
trivy_run convert --format template --template "@${HTML_TEMPLATE}" \
  --output /report/vuln-full.html /report/vuln-full.json
cat "${REPORT_DIR}/vuln-full.txt"

# 2. Gate: HIGH/CRITICAL CVEs not accepted in the ignore file fail the job.
# shellcheck disable=SC2054  # "HIGH,CRITICAL" is one argument
GATE=("${COMMON[@]}" --severity HIGH,CRITICAL --exit-code 1 --format table)
[ -f "${IGNOREFILE}" ] && GATE+=(--ignorefile "${IGNOREFILE}")
echo "--> [Vuln Scan 2/2] Gate: HIGH/CRITICAL not accepted in ${IGNOREFILE}"
GATE_RC=0
trivy_run "${GATE[@]}" --output /report/vuln-gate.txt . || GATE_RC=$?
cat "${REPORT_DIR}/vuln-gate.txt" 2>/dev/null || true
echo "--> Reports: ${REPORT_DIR}/vuln-full.{json,txt,html} and ${REPORT_DIR}/vuln-gate.txt"
[ "${GATE_RC}" -eq 0 ] || { echo "--> Vulnerability scan FAILED: HIGH/CRITICAL CVE(s) above." >&2; exit "${GATE_RC}"; }
echo "--> Vulnerability scan passed: no HIGH/CRITICAL CVEs outside ${IGNOREFILE}."
