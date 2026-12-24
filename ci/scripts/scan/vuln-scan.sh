#!/usr/bin/env bash
# Dependency vulnerability scan (SCA): Trivy "fs" on the NuGet lock files and Trivy "sbom" on the
# third-party C source in src/native/third_party (MCO-81), before anything is built. Every CI tool calls this. Fails on HIGH/CRITICAL CVEs that are not accepted in
# .trivyignore.yaml. The built image is scanned again later (scan-image-digest.sh): that
# covers OS packages in the base image, this covers our own NuGet dependencies, earlier.
#
#   vuln-scan.sh
#
# Coverage: every packages.lock.json in the repo (direct AND transitive NuGet packages).
# A project without a lock file is not covered. See docs/vulnerability-scanning.md.
# C libraries: every entry of third_party/dependencies.cdx.json, after a check that the files on disk
# are exactly the listed ones. How the CVE lookup works: docs/native-dependencies.md.
#
# Env:
#   TRIVY_IMAGE        scanner image (default: pinned in ci/tool-images.conf)
#   TRIVY_IGNOREFILE   repo-relative ignore file (default .trivyignore.yaml; accepted CVEs
#                      need a statement and an expiry date)
#   VULN_SCAN_RUNNER   docker (default, CI) | local (use a trivy binary on PATH)
#   REPORT_DIR         reports go here (default vuln-scan; upload as a CI artifact):
#                      vuln-full.json / .txt / .html (all CVEs), vuln-gate.txt (gate result),
#                      and the same four as native-* for the C libraries
#   NATIVE_DEPS_MANIFEST  repo-relative (default src/native/third_party/dependencies.cdx.json)
#   TRIVY_HTML_TEMPLATE  HTML template path (default /contrib/html.tpl, inside the image)
#   TRIVY_DB_VOLUME    docker volume for the vuln DB (default trivy-db-sca-<ci tool>)
#   HOST_WORKSPACE     repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # TRIVY_IMAGE (pinned)
IGNOREFILE="${TRIVY_IGNOREFILE:-.trivyignore.yaml}"
RUNNER="${VULN_SCAN_RUNNER:-docker}"
REPORT_DIR="${REPORT_DIR:-vuln-scan}"
MANIFEST="${NATIVE_DEPS_MANIFEST:-src/native/third_party/dependencies.cdx.json}"
NATIVE_DEPS="$(cd "$(dirname "$0")/.." && pwd)/lib/native_deps.py"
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
SBOM_COMMON=(sbom --scanners vuln --skip-db-update --cache-backend memory)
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
echo "--> [Vuln Scan 0/4] Update vulnerability DB"
case "${RUNNER}" in
  local)  trivy image --download-db-only --no-progress ;;
  docker) echo "    DB volume: ${DB_VOLUME}"
          docker run --rm -v "${DB_VOLUME}:/cache" "${TRIVY_IMAGE}" \
            image --download-db-only --no-progress --cache-dir /cache ;;
esac

# reports <name> <trivy args...>: every severity, ignore file NOT applied (accepted CVEs stay visible).
# Never fails the job. JSON, then a text table (printed and saved) and an HTML page.
reports() {
  local name="$1"; shift
  trivy_run "$@" --exit-code 0 --format json --output "/report/${name}-full.json"
  trivy_run convert --scanners vuln --format table --output "/report/${name}-full.txt" "/report/${name}-full.json"
  trivy_run convert --format template --template "@${HTML_TEMPLATE}" \
    --output "/report/${name}-full.html" "/report/${name}-full.json"
  cat "${REPORT_DIR}/${name}-full.txt"
}
# gate <name> <trivy args...>: HIGH/CRITICAL CVEs not accepted in the ignore file fail the job.
RC=0
gate() {
  local name="$1" rc=0 ignore=(); shift
  [ -f "${IGNOREFILE}" ] && ignore=(--ignorefile "${IGNOREFILE}")
  trivy_run "$@" --severity HIGH,CRITICAL --exit-code 1 --format table "${ignore[@]}" \
    --output "/report/${name}-gate.txt" || rc=$?
  cat "${REPORT_DIR}/${name}-gate.txt" 2>/dev/null || true
  [ "${rc}" -eq 0 ] || RC="${rc}"
}

echo "--> [Vuln Scan 1/4] NuGet report: all severities, including accepted CVEs (not gating)"
reports vuln "${COMMON[@]}" .
echo "--> [Vuln Scan 2/4] NuGet gate: HIGH/CRITICAL not accepted in ${IGNOREFILE}"
gate vuln "${COMMON[@]}" .

echo "--> [Vuln Scan 3/4] C libraries: files match ${MANIFEST}, and advisory data exists for each"
python3 -I "${NATIVE_DEPS}" check "${MANIFEST}"
[ ! -f "${IGNOREFILE}" ] || python3 -I "${NATIVE_DEPS%/*}/make_vex.py" check "${IGNOREFILE}" "${MANIFEST}"   # MCO-85: fail here, not after release
python3 -I "${NATIVE_DEPS}" query "${MANIFEST}" "${REPORT_DIR}/native-query.cdx.json"
python3 -I "${NATIVE_DEPS}" probe "${MANIFEST}" "${REPORT_DIR}/native-probe.cdx.json"
trivy_run "${SBOM_COMMON[@]}" --quiet --exit-code 0 --format json --output /report/native-probe.json /report/native-probe.cdx.json
python3 -I "${NATIVE_DEPS}" probe-result "${MANIFEST}" "${REPORT_DIR}/native-probe.json"
rm -f "${REPORT_DIR}/native-probe.json" "${REPORT_DIR}/native-probe.cdx.json"
reports native "${SBOM_COMMON[@]}" /report/native-query.cdx.json

echo "--> [Vuln Scan 4/4] C library gate: HIGH/CRITICAL not accepted in ${IGNOREFILE}"
gate native "${SBOM_COMMON[@]}" /report/native-query.cdx.json

echo "--> Reports: ${REPORT_DIR}/{vuln,native}-full.{json,txt,html} and ${REPORT_DIR}/{vuln,native}-gate.txt"
[ "${RC}" -eq 0 ] || { echo "--> Vulnerability scan FAILED: HIGH/CRITICAL CVE(s) above." >&2; exit "${RC}"; }
echo "--> Vulnerability scan passed: no HIGH/CRITICAL CVEs outside ${IGNOREFILE}."
