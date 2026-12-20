#!/usr/bin/env bash
# Lint scan, before anything is built: hadolint on every Dockerfile, ShellCheck on every shell script.
# Every CI tool calls this (audit stage). Runs both linters, then fails if either gate failed.
#
#   lint-scan.sh
#
# Gates (warning and above fail; info/style/notes are reported only):
#   hadolint   .hadolint.yaml (failure-threshold: warning; accepted rules listed there with a reason)
#   ShellCheck --severity=warning; .shellcheckrc sets source-path=SCRIPTDIR so sourced libs are followed
#
# Files: git-tracked only. Dockerfiles: Dockerfile, */Dockerfile, *.Dockerfile.
#        Scripts: *.sh plus .githooks/* (hooks have no extension).
#
# Env:
#   HADOLINT_IMAGE, SHELLCHECK_IMAGE  linter images (default: pinned in ci/tool-images.conf)
#   LINT_SCAN_RUNNER  docker (default, CI) | local (use hadolint and shellcheck on PATH)
#   REPORT_DIR        reports go here (default lint-scan; upload as a CI artifact):
#                     hadolint-full.{txt,json}, shellcheck-full.{txt,json} (all severities),
#                     lint-gate.txt (gate result)
#   HOST_WORKSPACE    repo path as the Docker host sees it (default $PWD; Jenkins DooD)
set -euo pipefail

# shellcheck source=../lib/tool-images.sh
. "$(dirname "$0")/../lib/tool-images.sh"   # HADOLINT_IMAGE, SHELLCHECK_IMAGE (pinned)
RUNNER="${LINT_SCAN_RUNNER:-docker}"
REPORT_DIR="${REPORT_DIR:-lint-scan}"
mkdir -p "${REPORT_DIR}"

mapfile -t DOCKERFILES < <(git ls-files 'Dockerfile' '*/Dockerfile' '*.Dockerfile')
mapfile -t SCRIPTS < <(git ls-files '*.sh' '.githooks/*')

lint() {   # lint hadolint|shellcheck <args...>   (stdout = linter output)
  local tool="$1"; shift
  case "${RUNNER}" in
    local) "${tool}" "$@" ;;
    docker)
      # Read-only workspace, no network, CI user: the linter can only read the repo.
      local image entry
      if [ "${tool}" = hadolint ]; then image="${HADOLINT_IMAGE}"; entry=(/bin/hadolint)
      else image="${SHELLCHECK_IMAGE}"; entry=(); fi   # this image has ENTRYPOINT /bin/shellcheck
      docker run --rm --network none --user "$(id -u):$(id -g)" \
        -v "${HOST_WORKSPACE:-$PWD}:/workspace:ro" -w /workspace \
        "${image}" "${entry[@]}" "$@"
      ;;
    *) echo "LINT_SCAN_RUNNER must be docker or local" >&2; exit 2 ;;
  esac
}

GATE="${REPORT_DIR}/lint-gate.txt"
: > "${GATE}"
FAILED=0

# 1. Full reports, every severity, never failing: nothing is hidden by the gate threshold.
echo "--> [Lint 1/2] Full reports: ${#DOCKERFILES[@]} Dockerfile(s), ${#SCRIPTS[@]} script(s), all severities (not gating)"
# hadolint full report uses ci/hadolint-full-report.yaml (no accepted rules), so DL3008 still shows.
lint hadolint --config ci/hadolint-full-report.yaml --no-fail --no-color "${DOCKERFILES[@]}" \
  > "${REPORT_DIR}/hadolint-full.txt" || true
lint hadolint --config ci/hadolint-full-report.yaml --no-fail --format json "${DOCKERFILES[@]}" \
  > "${REPORT_DIR}/hadolint-full.json" || true
lint shellcheck --severity=style --format=gcc "${SCRIPTS[@]}" > "${REPORT_DIR}/shellcheck-full.txt" || true
lint shellcheck --severity=style --format=json1 "${SCRIPTS[@]}" > "${REPORT_DIR}/shellcheck-full.json" || true
echo "    hadolint: $(grep -c . "${REPORT_DIR}/hadolint-full.txt" || true) finding(s); shellcheck: $(grep -c . "${REPORT_DIR}/shellcheck-full.txt" || true) finding(s) (all severities)"

# 2. Gates.
echo "--> [Lint 2/2] Gates: warning and above"
gate() {   # gate <name> <linter args...>
  local name="$1" rc=0 out; shift
  out="$(lint "$@" 2>&1)" || rc=$?
  { echo "## ${name}"; [ -n "${out}" ] && echo "${out}"
    if [ "${rc}" -eq 0 ]; then echo "RESULT: PASS (exit 0)"; else echo "RESULT: FAIL (exit ${rc})"; fi
    echo; } >> "${GATE}"
  [ "${rc}" -eq 0 ] || FAILED=1
}
gate "hadolint ${HADOLINT_IMAGE%%@*} (.hadolint.yaml)" hadolint --config .hadolint.yaml --no-color "${DOCKERFILES[@]}"
gate "shellcheck ${SHELLCHECK_IMAGE%%@*} (--severity=warning)" shellcheck --severity=warning --format=gcc "${SCRIPTS[@]}"
cat "${GATE}"
echo "--> Reports: ${REPORT_DIR}/{hadolint,shellcheck}-full.{txt,json} and ${GATE}"
[ "${FAILED}" -eq 0 ] || { echo "--> Lint scan FAILED: fix the findings above (or accept a hadolint rule in .hadolint.yaml with a reason)." >&2; exit 1; }
echo "--> Lint scan passed: no hadolint or ShellCheck findings at warning or above."
