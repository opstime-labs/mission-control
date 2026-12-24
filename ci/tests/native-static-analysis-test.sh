#!/usr/bin/env bash
# Local test for ci/scripts/in-container/native-static-analysis.sh (needs cppcheck, clang-tidy, gcc).
# The real src/native passes; the same code with a planted bug fails, and the report names it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S="${ROOT}/ci/scripts/in-container/native-static-analysis.sh"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
export SKIP_SEEDED_COMPARISON=1

NATIVE_DIR="${ROOT}/src/native" REPORT_DIR="${WORK}/ok" "${S}" >/dev/null 2>&1 || fail "src/native has findings"
for f in cppcheck.txt clang-tidy.txt gcc-analyzer.txt tool-versions.txt; do
  [ -f "${WORK}/ok/${f}" ] || fail "report ${f} missing"
done
for f in cppcheck.txt clang-tidy.txt gcc-analyzer.txt; do
  grep -q '^# command: ' "${WORK}/ok/${f}" || fail "${f} has no header"
  grep -q '^RESULT: PASS, 0 findings' "${WORK}/ok/${f}" || fail "${f} has no PASS result line"
done
grep -q '<errors>' "${WORK}/ok/cppcheck.xml" || fail "cppcheck.xml missing"
if grep -q '<error ' "${WORK}/ok/cppcheck.xml"; then fail "cppcheck.xml lists errors for clean code"; fi
pass "src/native: 0 findings, each report has a header and RESULT: PASS; cppcheck.xml with no errors"

mkdir -p "${WORK}/bad"
cp "${ROOT}"/src/native/*.c "${ROOT}"/src/native/*.h "${WORK}/bad/"
cp -R "${ROOT}/src/native/third_party" "${WORK}/bad/"
# Planted: heap overflow (CWE-122) in a helper, the kind of bug a HAL change could add.
cat >> "${WORK}/bad/sensor_hal.c" <<'C'

#include <stdlib.h>
#include <string.h>
int sensor_tag_len(void) {
    char *tag = malloc(4);
    if (tag == NULL) return -1;
    strcpy(tag, "HAL01");
    int n = (int)strlen(tag);
    free(tag);
    return n;
}
C
if NATIVE_DIR="${WORK}/bad" REPORT_DIR="${WORK}/badr" "${S}" >/dev/null 2>&1; then fail "planted heap overflow passed"; fi
# A FINDING line (file:line:), not just the file name in the header.
grep -qE 'sensor_hal\.c:[0-9]+' "${WORK}/badr/cppcheck.txt" "${WORK}/badr/clang-tidy.txt" "${WORK}/badr/gcc-analyzer.txt" \
  || fail "no finding names sensor_hal.c:<line>"
grep -q '^RESULT: FAIL' "${WORK}/badr/cppcheck.txt" "${WORK}/badr/clang-tidy.txt" "${WORK}/badr/gcc-analyzer.txt" \
  || fail "no report says RESULT: FAIL"
grep -qE '<location file="[^"]*sensor_hal\.c" line="[0-9]+"' "${WORK}/badr/cppcheck.xml" || fail "cppcheck.xml does not locate the planted bug"
pass "planted heap overflow fails the gate; a report shows sensor_hal.c:<line> and RESULT: FAIL; cppcheck.xml has it too"
echo "ALL CHECKS PASSED"
