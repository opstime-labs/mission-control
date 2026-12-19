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
pass "src/native: 0 findings, reports written"

mkdir -p "${WORK}/bad"
cp "${ROOT}"/src/native/*.c "${ROOT}"/src/native/*.h "${WORK}/bad/"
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
grep -q 'sensor_hal.c' "${WORK}/badr/cppcheck.txt" "${WORK}/badr/clang-tidy.txt" "${WORK}/badr/gcc-analyzer.txt" \
  || fail "report does not name the file"
pass "planted heap overflow fails the gate and the report names sensor_hal.c"
echo "ALL CHECKS PASSED"
