#!/usr/bin/env bash
# Static analysis gate for our C code (src/native), MCO-52. Runs INSIDE the dotnet-builder image
# (r3+: cppcheck, clang-tidy, gcc) from dotnet-build-test.sh; also runs locally with the same tools.
# Fails on ANY finding from any of the three tools. Then runs the planted-bug comparison
# (tests/c-seeded), which never fails the build: it records which tool catches which bug class.
#
# Writes cppcheck.txt, clang-tidy.txt, gcc-analyzer.txt (the gate's record) and cppcheck.xml (for DefectDojo).
# Env: NATIVE_DIR (default src/native)  REPORT_DIR (default native-scan)
#      SKIP_SEEDED_COMPARISON=1 to skip the comparison
set -euo pipefail
NATIVE_DIR="${NATIVE_DIR:-src/native}"
REPORT_DIR="${REPORT_DIR:-native-scan}"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
mkdir -p "${REPORT_DIR}"
REPORT_DIR="$(cd "${REPORT_DIR}" && pwd)"
mapfile -t SOURCES < <(find "${NATIVE_DIR}" -maxdepth 1 -name '*.c' | sort)
# Third-party source (third_party/) is not analysed: this gate is for our own code. Its headers are found
# as system headers, so findings inside them do not count. Third-party code gets the CVE gate instead.
INCLUDES=(); for d in "${NATIVE_DIR}"/third_party/*/; do [ ! -d "$d" ] || INCLUDES+=(-isystem "${d%/}"); done
[ "${#SOURCES[@]}" -gt 0 ] || { echo "No C sources in ${NATIVE_DIR}" >&2; exit 2; }

# Same tool settings as ci/tests/c-seeded-compare.sh, so the comparison describes this gate.
TIDY_CHECKS='-*,clang-analyzer-*,bugprone-*,cert-*,-clang-analyzer-security.insecureAPI.DeprecatedOrUnsafeBufferHandling'
{ cppcheck --version; clang-tidy --version | grep -i version; gcc --version | head -1; } > "${REPORT_DIR}/tool-versions.txt"
echo "--> [Native static] $(paste -sd';' "${REPORT_DIR}/tool-versions.txt")"

# Each report = header (tool, version, command, files) + findings + one RESULT line, so an
# empty-findings report is evidence the tool RAN and found nothing, not a missing run.
# write_report <name> <version> <command> <exit code>  (findings already in <name>.findings)
write_report() {
  local name="$1" version="$2" cmd="$3" rc="$4" n
  n=$(grep -cE ':[0-9]+(:[0-9]+)?: ' "${REPORT_DIR}/${name}.findings" || true)
  { echo "# tool:    ${version}"
    echo "# command: ${cmd}"
    echo "# files:   ${SOURCES[*]}"
    echo "# date:    $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "# ----"
    cat "${REPORT_DIR}/${name}.findings"
    echo "# ----"
    if [ "${rc}" -eq 0 ]; then echo "RESULT: PASS, 0 findings (exit ${rc})"
    else echo "RESULT: FAIL, ${n} finding line(s) (exit ${rc})"; fi
  } > "${REPORT_DIR}/${name}.txt"
  if [ "${rc}" -ne 0 ]; then echo "    ${name}:"; sed 's/^/      /' "${REPORT_DIR}/${name}.findings"; fi
  rm -f "${REPORT_DIR}/${name}.findings"
}

RC=0
echo "--> [Native static 1/3] cppcheck"
CPPCHECK_ARGS=('--enable=warning,style,performance,portability' --inconclusive --std=c11 --library=posix
  --suppress=missingIncludeSystem --error-exitcode=1 -q --template='{file}:{line}: {severity}/{id}: {message}')
CPP_RC=0
cppcheck "${CPPCHECK_ARGS[@]}" "${SOURCES[@]}" > "${REPORT_DIR}/cppcheck.findings" 2>&1 || CPP_RC=$?
write_report cppcheck "$(cppcheck --version)" "cppcheck ${CPPCHECK_ARGS[*]}" "${CPP_RC}"
# The same check as XML (with CWE ids) for DefectDojo's Cppcheck parser (MCO-66). Never decides the gate.
XML_ARGS=(); for a in "${CPPCHECK_ARGS[@]}"; do case "$a" in --template=*|--error-exitcode=*) ;; *) XML_ARGS+=("$a") ;; esac; done
cppcheck "${XML_ARGS[@]}" --xml --output-file="${REPORT_DIR}/cppcheck.xml" "${SOURCES[@]}" 2>/dev/null || true
[ "${CPP_RC}" -eq 0 ] || RC=1

echo "--> [Native static 2/3] clang-tidy (clang-analyzer, bugprone, cert)"
TIDY_RC=0
clang-tidy --quiet "${SOURCES[@]}" --checks="${TIDY_CHECKS}" --warnings-as-errors='*' -- -std=c11 "${INCLUDES[@]}" \
  > "${REPORT_DIR}/clang-tidy.raw" 2>&1 || TIDY_RC=$?
grep -v 'warnings generated\|^\[[0-9]*/[0-9]*\] Processing' "${REPORT_DIR}/clang-tidy.raw" \
  > "${REPORT_DIR}/clang-tidy.findings" || true
rm -f "${REPORT_DIR}/clang-tidy.raw"
write_report clang-tidy "$(clang-tidy --version | grep -i version | sed 's/^ *//')" \
  "clang-tidy --quiet --checks=${TIDY_CHECKS} --warnings-as-errors=* -- -std=c11" "${TIDY_RC}"
[ "${TIDY_RC}" -eq 0 ] || RC=1

echo "--> [Native static 3/3] gcc -fanalyzer"
GCC_RC=0
: > "${REPORT_DIR}/gcc-analyzer.findings"
for f in "${SOURCES[@]}"; do
  gcc -std=c11 -Wall -Wextra -Werror -fanalyzer "${INCLUDES[@]}" -c "${f}" -o /dev/null \
    >> "${REPORT_DIR}/gcc-analyzer.findings" 2>&1 || GCC_RC=1
done
write_report gcc-analyzer "$(gcc --version | head -1)" "gcc -std=c11 -Wall -Wextra -Werror -fanalyzer -c <file>" "${GCC_RC}"
[ "${GCC_RC}" -eq 0 ] || RC=1
[ "${RC}" -eq 0 ] || { echo "--> Native static analysis FAILED: findings above (reports in ${REPORT_DIR}/)." >&2; exit 1; }
echo "--> Native static analysis passed: 0 findings from cppcheck, clang-tidy, gcc -fanalyzer."

if [ -z "${SKIP_SEEDED_COMPARISON:-}" ] && [ -d "${ROOT}/tests/c-seeded" ]; then
  echo "--> [Planted-bug comparison] not gating; matrix in ${REPORT_DIR}/seeded-comparison.md"
  "${ROOT}/ci/tests/c-seeded-compare.sh" "${REPORT_DIR}/seeded-comparison.md" 2>/dev/null \
    && cat "${REPORT_DIR}/seeded-comparison.md" || echo "    (comparison did not complete; not a build failure)"
fi
