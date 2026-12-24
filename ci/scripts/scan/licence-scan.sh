#!/usr/bin/env bash
# Licence gate: every NuGet package in a lock file (direct AND transitive, MCO-63) and every vendored C
# library (src/native/third_party, MCO-81) must have a licence on the allow list in
# ci/licence-policy.json. Called by build-and-test.sh right
# after the locked restore and BEFORE the build, because Trivy reads each licence from the .nuspec
# in the restored packages folder (the lock file has no licence data).
#
#   licence-scan.sh
#
# A package whose .nuspec has no SPDX expression (deprecated licenseUrl) is UNKNOWN and fails,
# unless ci/licence-policy.json has a hand-checked exception (evidence + expiry) for that version.
# Trivy alone would skip such a package without a word; licence_gate.py is what catches it.
#
# A C library has no package metadata: its licence is declared in third_party/dependencies.cdx.json, and
# Trivy must recognise the same licence in the library's own files.
#
# Env:
#   NUGET_PACKAGES_DIR   restored packages folder, repo-relative (default .nuget_packages, where
#                        build-and-test.sh restores). Local runs: point it at ~/.nuget/packages.
#   LICENCE_POLICY       policy file (default ci/licence-policy.json)
#   LICENCE_FINDINGS_CONFIG  Trivy config for the DefectDojo report (default ci/trivy-licence.yaml)
#   NATIVE_DEPS_MANIFEST  C libraries (default src/native/third_party/dependencies.cdx.json)
#   LICENCE_SCAN_RUNNER  docker (default, CI) | local (use a trivy binary on PATH)
#   REPORT_DIR           reports go here (default licence-scan; upload as a CI artifact):
#                        licence-full.json (Trivy, unfiltered: what the gate reads),
#                        licence-findings.json (Trivy, HIGH/CRITICAL only, no tests/: what
#                        DefectDojo gets, MCO-70), licence-native.json (Trivy, licence texts of the C
#                        libraries), licence-report.txt (every package),
#                        licence-gate.txt (failures + RESULT line)
#   TRIVY_IMAGE          scanner image (default: pinned in ci/tool-images.conf)
#   HOST_WORKSPACE       repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/tool-images.sh
. "${SCRIPTS}/lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
PKG_DIR="${NUGET_PACKAGES_DIR:-.nuget_packages}"
POLICY="${LICENCE_POLICY:-ci/licence-policy.json}"
FINDINGS_CONFIG="${LICENCE_FINDINGS_CONFIG:-ci/trivy-licence.yaml}"
MANIFEST="${NATIVE_DEPS_MANIFEST:-src/native/third_party/dependencies.cdx.json}"
RUNNER="${LICENCE_SCAN_RUNNER:-docker}"
REPORT_DIR="${REPORT_DIR:-licence-scan}"

[ -d "${PKG_DIR}" ] || { echo "No restored packages in ${PKG_DIR}: run the locked restore first." >&2; exit 2; }
[ -f "${POLICY}" ]  || { echo "Licence policy ${POLICY} not found." >&2; exit 2; }
[ -f "${FINDINGS_CONFIG}" ] || { echo "Trivy licence config ${FINDINGS_CONFIG} not found." >&2; exit 2; }
[ -f "${MANIFEST}" ] || { echo "C library manifest ${MANIFEST} not found." >&2; exit 2; }
mkdir -p "${REPORT_DIR}"

# PKG_DIR must be inside the workspace in docker mode (it is mounted from there).
if [ "${RUNNER}" = docker ]; then
  case "${PKG_DIR}" in /*|..*) echo "NUGET_PACKAGES_DIR must be repo-relative in docker mode" >&2; exit 2 ;; esac
fi

SCAN_DIR=.
# Licence scanning needs no vulnerability DB: no network, no cache volume.
trivy_licences() {   # trivy_licences <report file name> <trivy args...>
  local out="$1"; shift
  local args=(fs --skip-db-update --cache-backend memory --format json --exit-code 0 "$@")
  case "${RUNNER}" in
    local)
      NUGET_PACKAGES="$(cd "${PKG_DIR}" && pwd)" trivy "${args[@]}" --output "${REPORT_DIR}/${out}" "${SCAN_DIR}"
      ;;
    docker)
      docker run --rm --network none \
        --user "$(id -u):$(id -g)" -e HOME=/tmp \
        -e NUGET_PACKAGES="/workspace/${PKG_DIR}" \
        -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" \
        -v "${HOST_WORKSPACE:-$PWD}/${REPORT_DIR}:/report" \
        -w /workspace \
        "${TRIVY_IMAGE}" "${args[@]}" --output "/report/${out}" "${SCAN_DIR}"
      ;;
    *) echo "LICENCE_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

echo "--> [Licence 1/4] Trivy: licences of every NuGet package (from .nuspec in ${PKG_DIR})"
# --config "": the gate needs every package, so no config file may filter this scan.
# --skip-dirs: the packages folder sits in the workspace; only our own lock files are scanned.
trivy_licences licence-full.json --config "" --scanners license --list-all-pkgs --skip-dirs "${PKG_DIR}"

# Before the gate, so a build that fails on a GPL package still reports it to DefectDojo.
echo "--> [Licence 2/4] Trivy: findings for DefectDojo (${FINDINGS_CONFIG})"
trivy_licences licence-findings.json --config "${FINDINGS_CONFIG}"

echo "--> [Licence 3/4] Trivy: licence texts of the C libraries ($(dirname "${MANIFEST}"))"
SCAN_DIR="$(dirname "${MANIFEST}")"
trivy_licences licence-native.json --config "" --scanners license --license-full

echo "--> [Licence 4/4] Gate: allow list + exceptions in ${POLICY}"
GATE_RC=0
python3 -I "${SCRIPTS}/lib/licence_gate.py" "${REPORT_DIR}/licence-full.json" "${POLICY}" \
  "${REPORT_DIR}/licence-report.txt" "${REPORT_DIR}/licence-gate.txt" \
  "${MANIFEST}" "${REPORT_DIR}/licence-native.json" || GATE_RC=$?
cat "${REPORT_DIR}/licence-report.txt"
echo
cat "${REPORT_DIR}/licence-gate.txt"
echo "--> Reports: ${REPORT_DIR}/licence-full.json, licence-findings.json, licence-native.json, licence-report.txt, licence-gate.txt"
[ "${GATE_RC}" -eq 0 ] || { echo "--> Licence gate FAILED: see the FAIL lines above." >&2; exit "${GATE_RC}"; }
echo "--> Licence gate passed."
