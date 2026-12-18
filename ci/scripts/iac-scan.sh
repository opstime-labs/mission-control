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
#   HOST_WORKSPACE     repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

# shellcheck source=lib/tool-images.sh
. "$(dirname "$0")/lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
IGNOREFILE="${TRIVY_IGNOREFILE:-.trivyignore.yaml}"
RUNNER="${IAC_SCAN_RUNNER:-docker}"

# --skip-check-update: use the checks built into the pinned Trivy version, so the same commit
# gives the same result and the scan needs no network (and no shared cache volume). Trivy then
# logs "ERROR ... Falling back to embedded checks": expected here, not a failure.
COMMON=(config --skip-check-update --format table)

trivy_run() {
  case "${RUNNER}" in
    local) trivy "$@" . ;;
    docker)
      # Read-only workspace, no network, run as the CI user: the scanner can only read the repo.
      docker run --rm --network none \
        --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" -w /workspace \
        "${TRIVY_IMAGE}" "$@" .
      ;;
    *) echo "IAC_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

# 1. Full report, every severity, ignore file NOT applied: shows accepted and low findings in
#    the job log so nothing is hidden. Never fails the job.
echo "--> [IaC Scan 1/2] Full report: all severities, including accepted findings (not gating)"
trivy_run "${COMMON[@]}" --exit-code 0

# 2. Gate: HIGH/CRITICAL that are not accepted in the ignore file fail the job.
# shellcheck disable=SC2054  # "HIGH,CRITICAL" is one argument
GATE=("${COMMON[@]}" --severity HIGH,CRITICAL --exit-code 1)
[ -f "${IGNOREFILE}" ] && GATE+=(--ignorefile "${IGNOREFILE}")
echo "--> [IaC Scan 2/2] Gate: HIGH/CRITICAL not accepted in ${IGNOREFILE}"
trivy_run "${GATE[@]}"
echo "--> IaC scan passed: no HIGH/CRITICAL misconfigurations outside ${IGNOREFILE}."
