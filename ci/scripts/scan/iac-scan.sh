#!/usr/bin/env bash
# IaC misconfiguration scan (Trivy "config") of the repo, before anything is built. Every CI
# tool calls this. Fails on HIGH/CRITICAL findings that are not accepted in .trivyignore.yaml.
#
#   iac-scan.sh
#
# Coverage (Trivy 0.77): Dockerfiles. NOT covered: docker-compose (not a Trivy config type) and
# Ansible (Trivy only checks AWS S3 cloud modules in playbooks). See docs/iac-scanning.md.
#
# Env:
#   TRIVY_IMAGE        scanner image (default: pinned in ci/tool-images.conf)
#   TRIVY_IGNOREFILE   repo-relative ignore file (default .trivyignore.yaml; accepted findings
#                      need a statement and an expiry date)
#   IAC_SCAN_RUNNER    docker (default, CI) | local (use a trivy binary on PATH)
#   REPORT_DIR         reports go here (default iac-scan; upload as a CI artifact):
#                      iac-full.json / .txt / .html (all findings), iac-gate.txt (gate result)
#   TRIVY_HTML_TEMPLATE  HTML template path (default /contrib/html.tpl, inside the image)
#   HOST_WORKSPACE     repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
IGNOREFILE="${TRIVY_IGNOREFILE:-.trivyignore.yaml}"
RUNNER="${IAC_SCAN_RUNNER:-docker}"
REPORT_DIR="${REPORT_DIR:-iac-scan}"
# Trivy's HTML template ships in the image at /contrib/html.tpl; set TRIVY_HTML_TEMPLATE for a
# local binary (contrib/html.tpl in the Trivy source).
HTML_TEMPLATE="${TRIVY_HTML_TEMPLATE:-/contrib/html.tpl}"

# --skip-check-update: use the checks built into the pinned Trivy version, so the same commit
# gives the same result and the scan needs no network (and no shared cache volume). Trivy then
# logs "ERROR ... Falling back to embedded checks": expected here, not a failure.
COMMON=(config --skip-check-update)
mkdir -p "${REPORT_DIR}"

trivy_run() {   # trivy_run <args...>   (paths under /report are the report dir)
  case "${RUNNER}" in
    local)
      # Map /report/... to the local report dir so both runners take the same arguments.
      local a args=()
      for a in "$@"; do args+=("${a//\/report/${REPORT_DIR}}"); done
      # env -u: Trivy reads TRIVY_IGNOREFILE itself; only the gate pass may apply it.
      env -u TRIVY_IGNOREFILE trivy "${args[@]}"
      ;;
    docker)
      # Read-only workspace, no network, run as the CI user: the scanner can only read the repo
      # and write its reports.
      docker run --rm --network none \
        --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
        -v "${HOST_WORKSPACE:-$PWD}/${REPORT_DIR}:/report" \
        -w /workspace \
        "${TRIVY_IMAGE}" "$@"
      ;;
    *) echo "IAC_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

# 1. Full report, every severity, ignore file NOT applied: shows accepted and low findings so
#    nothing is hidden. Never fails the job. Saved as JSON (machine-readable), then converted to
#    a text table (printed to the log and saved) and an HTML page.
echo "--> [IaC Scan 1/2] Full report: all severities, including accepted findings (not gating)"
trivy_run "${COMMON[@]}" --exit-code 0 --format json --output /report/iac-full.json .
trivy_run convert --format table --output /report/iac-full.txt /report/iac-full.json
trivy_run convert --format template --template "@${HTML_TEMPLATE}" \
  --output /report/iac-full.html /report/iac-full.json
cat "${REPORT_DIR}/iac-full.txt"

# 2. Gate: HIGH/CRITICAL that are not accepted in the ignore file fail the job.
# shellcheck disable=SC2054  # "HIGH,CRITICAL" is one argument
GATE=("${COMMON[@]}" --severity HIGH,CRITICAL --exit-code 1 --format table)
[ -f "${IGNOREFILE}" ] && GATE+=(--ignorefile "${IGNOREFILE}")
echo "--> [IaC Scan 2/2] Gate: HIGH/CRITICAL not accepted in ${IGNOREFILE}"
GATE_RC=0
trivy_run "${GATE[@]}" --output /report/iac-gate.txt . || GATE_RC=$?
cat "${REPORT_DIR}/iac-gate.txt" 2>/dev/null || true   # print the gate result even when it fails
echo "--> Reports: ${REPORT_DIR}/iac-full.{json,txt,html} and ${REPORT_DIR}/iac-gate.txt"
[ "${GATE_RC}" -eq 0 ] || { echo "--> IaC scan FAILED: HIGH/CRITICAL misconfiguration(s) above." >&2; exit "${GATE_RC}"; }
echo "--> IaC scan passed: no HIGH/CRITICAL misconfigurations outside ${IGNOREFILE}."
