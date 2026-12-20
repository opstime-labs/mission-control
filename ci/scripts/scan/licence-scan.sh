#!/usr/bin/env bash
# NuGet licence gate (MCO-63): every NuGet package in a lock file (direct AND transitive) must
# have a licence on the allow list in ci/licence-policy.json. Called by build-and-test.sh right
# after the locked restore and BEFORE the build, because Trivy reads each licence from the .nuspec
# in the restored packages folder (the lock file has no licence data).
#
#   licence-scan.sh
#
# A package whose .nuspec has no SPDX expression (deprecated licenseUrl) is UNKNOWN and fails,
# unless ci/licence-policy.json has a hand-checked exception (evidence + expiry) for that version.
# Trivy alone would skip such a package without a word; licence_gate.py is what catches it.
#
# Env:
#   NUGET_PACKAGES_DIR   restored packages folder, repo-relative (default .nuget_packages, where
#                        build-and-test.sh restores). Local runs: point it at ~/.nuget/packages.
#   LICENCE_POLICY       policy file (default ci/licence-policy.json)
#   LICENCE_SCAN_RUNNER  docker (default, CI) | local (use a trivy binary on PATH)
#   REPORT_DIR           reports go here (default licence-scan; upload as a CI artifact):
#                        licence-full.json (Trivy), licence-report.txt (every package),
#                        licence-gate.txt (failures + RESULT line)
#   TRIVY_IMAGE          scanner image (default: pinned in ci/tool-images.conf)
#   HOST_WORKSPACE       repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/tool-images.sh
. "${SCRIPTS}/lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
PKG_DIR="${NUGET_PACKAGES_DIR:-.nuget_packages}"
POLICY="${LICENCE_POLICY:-ci/licence-policy.json}"
RUNNER="${LICENCE_SCAN_RUNNER:-docker}"
REPORT_DIR="${REPORT_DIR:-licence-scan}"

[ -d "${PKG_DIR}" ] || { echo "No restored packages in ${PKG_DIR}: run the locked restore first." >&2; exit 2; }
[ -f "${POLICY}" ]  || { echo "Licence policy ${POLICY} not found." >&2; exit 2; }
mkdir -p "${REPORT_DIR}"

# Licence scanning needs no vulnerability DB: no network, no cache volume.
# --skip-dirs: the packages folder sits in the workspace; only our own lock files are scanned.
ARGS=(fs --scanners license --list-all-pkgs --skip-db-update --cache-backend memory
      --skip-dirs "${PKG_DIR}" --format json --exit-code 0)

echo "--> [Licence 1/2] Trivy: licences of every NuGet package (from .nuspec in ${PKG_DIR})"
case "${RUNNER}" in
  local)
    NUGET_PACKAGES="$(cd "${PKG_DIR}" && pwd)" trivy "${ARGS[@]}" --output "${REPORT_DIR}/licence-full.json" .
    ;;
  docker)
    # PKG_DIR must be inside the workspace (it is mounted from there).
    case "${PKG_DIR}" in /*|..*) echo "NUGET_PACKAGES_DIR must be repo-relative in docker mode" >&2; exit 2 ;; esac
    docker run --rm --network none \
      --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -e NUGET_PACKAGES="/workspace/${PKG_DIR}" \
      -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
      -v "${HOST_WORKSPACE:-$PWD}/${REPORT_DIR}:/report" \
      -w /workspace \
      "${TRIVY_IMAGE}" "${ARGS[@]}" --output /report/licence-full.json .
    ;;
  *) echo "LICENCE_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
esac

echo "--> [Licence 2/2] Gate: allow list + exceptions in ${POLICY}"
GATE_RC=0
python3 -I "${SCRIPTS}/lib/licence_gate.py" "${REPORT_DIR}/licence-full.json" "${POLICY}" \
  "${REPORT_DIR}/licence-report.txt" "${REPORT_DIR}/licence-gate.txt" || GATE_RC=$?
cat "${REPORT_DIR}/licence-report.txt"
echo
cat "${REPORT_DIR}/licence-gate.txt"
echo "--> Reports: ${REPORT_DIR}/licence-full.json, licence-report.txt, licence-gate.txt"
[ "${GATE_RC}" -eq 0 ] || { echo "--> Licence gate FAILED: see the FAIL lines above." >&2; exit "${GATE_RC}"; }
echo "--> Licence gate passed."
