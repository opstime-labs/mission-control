#!/usr/bin/env bash
# Static analysis gate for our C code (src/native), MCO-52. Runs INSIDE the dotnet-builder image
# (r3+: cppcheck, clang-tidy, gcc) from dotnet-build-test.sh; also runs locally with the same tools.
# Fails on ANY finding from any of the three tools. Then runs the planted-bug comparison
# (tests/c-seeded), which never fails the build: it records which tool catches which bug class.
#
# Env: NATIVE_DIR (default src/native)  REPORT_DIR (default native-scan)
#      SKIP_SEEDED_COMPARISON=1 to skip the comparison
set -euo pipefail
NATIVE_DIR="${NATIVE_DIR:-src/native}"
REPORT_DIR="${REPORT_DIR:-native-scan}"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
mkdir -p "${REPORT_DIR}"
REPORT_DIR="$(cd "${REPORT_DIR}" && pwd)"
mapfile -t SOURCES < <(find "${NATIVE_DIR}" -maxdepth 1 -name '*.c' | sort)
[ "${#SOURCES[@]}" -gt 0 ] || { echo "No C sources in ${NATIVE_DIR}" >&2; exit 2; }

# Same tool settings as ci/tests/c-seeded-compare.sh, so the comparison describes this gate.
TIDY_CHECKS='-*,clang-analyzer-*,bugprone-*,cert-*,-clang-analyzer-security.insecureAPI.DeprecatedOrUnsafeBufferHandling'
{ cppcheck --version; clang-tidy --version | grep -i version; gcc --version | head -1; } > "${REPORT_DIR}/tool-versions.txt"
echo "--> [Native static] $(paste -sd';' "${REPORT_DIR}/tool-versions.txt")"

RC=0
echo "--> [Native static 1/3] cppcheck"
cppcheck --enable=warning,style,performance,portability --inconclusive --std=c11 --library=posix \
  --suppress=missingIncludeSystem --error-exitcode=1 -q \
  --template='{file}:{line}: {severity}/{id}: {message}' "${SOURCES[@]}" \
  > "${REPORT_DIR}/cppcheck.txt" 2>&1 || RC=1
echo "--> [Native static 2/3] clang-tidy (clang-analyzer, bugprone, cert)"
TIDY_RC=0
clang-tidy --quiet "${SOURCES[@]}" --checks="${TIDY_CHECKS}" --warnings-as-errors='*' -- -std=c11 \
  > "${REPORT_DIR}/clang-tidy.raw" 2>&1 || TIDY_RC=$?
grep -v 'warnings generated\|^\[[0-9]*/[0-9]*\] Processing' "${REPORT_DIR}/clang-tidy.raw" \
  > "${REPORT_DIR}/clang-tidy.txt" || true
rm -f "${REPORT_DIR}/clang-tidy.raw"
[ "${TIDY_RC}" -eq 0 ] || RC=1
echo "--> [Native static 3/3] gcc -fanalyzer"
: > "${REPORT_DIR}/gcc-analyzer.txt"
for f in "${SOURCES[@]}"; do
  gcc -std=c11 -Wall -Wextra -Werror -fanalyzer -c "${f}" -o /dev/null >> "${REPORT_DIR}/gcc-analyzer.txt" 2>&1 || RC=1
done
for t in cppcheck clang-tidy gcc-analyzer; do
  if [ -s "${REPORT_DIR}/${t}.txt" ]; then echo "    ${t}:"; sed 's/^/      /' "${REPORT_DIR}/${t}.txt"; fi
done
[ "${RC}" -eq 0 ] || { echo "--> Native static analysis FAILED: findings above (reports in ${REPORT_DIR}/)." >&2; exit 1; }
echo "--> Native static analysis passed: 0 findings from cppcheck, clang-tidy, gcc -fanalyzer."

if [ -z "${SKIP_SEEDED_COMPARISON:-}" ] && [ -d "${ROOT}/tests/c-seeded" ]; then
  echo "--> [Planted-bug comparison] not gating; matrix in ${REPORT_DIR}/seeded-comparison.md"
  "${ROOT}/ci/tests/c-seeded-compare.sh" "${REPORT_DIR}/seeded-comparison.md" 2>/dev/null \
    && cat "${REPORT_DIR}/seeded-comparison.md" || echo "    (comparison did not complete; not a build failure)"
fi
