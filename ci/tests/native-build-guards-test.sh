#!/usr/bin/env bash
# The build must enforce the reasons given for the accepted cJSON CVEs in .trivyignore.yaml (MCO-81).
#   ci/tests/native-build-guards-test.sh      needs cmake, gcc, nm. No network.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
build() {   # build <source dir> [cmake args]
  local src="$1"; shift
  rm -rf "${WORK}/build"
  { cmake -S "${src}" -B "${WORK}/build" "$@" && cmake --build "${WORK}/build"; } > "${WORK}/log" 2>&1
}

for type in Debug Release; do
  build "${ROOT}/src/native" -DCMAKE_BUILD_TYPE="${type}" || { cat "${WORK}/log"; fail "${type} build"; }
  "${WORK}/build/test_sensor_hal" || fail "${type} self-test"
  exported="$(nm -D --defined-only "${WORK}/build/libsensor_hal.so" | awk '{print $3}' | sort | paste -sd' ')"
  [ "${exported}" = "read_sensor_frame sensor_frame_to_json" ] || fail "${type} exports: ${exported}"
done
pass "Debug and Release build; only our two functions are exported"

# Code that uses a function with an accepted CVE.
cp -R "${ROOT}/src/native" "${WORK}/bad"
sed -i 's/    cJSON_Delete(json);/    if (cJSON_Compare(json, json, 1) == 0) { length = -1; }\n&/' "${WORK}/bad/sensor_hal.c"
if build "${WORK}/bad"; then fail "a call to cJSON_Compare was built"; fi
if grep -q "cJSON_Compare is in" "${WORK}/log"; then pass "a call to cJSON_Compare fails the build (CVE-2026-67216)"
else cat "${WORK}/log"; fail "cJSON_Compare: wrong reason"; fi

# Third-party source that is not the approved one (MCO-86).
refused() {   # refused <what> <text the log must contain>
  if build "${WORK}/tp"; then fail "$1 was built"; fi
  if [[ "$(tr -s '\n ' ' ' < "${WORK}/log")" == *"$2"* ]]; then pass "$1 stops the build"
  else cat "${WORK}/log"; fail "$1: wrong reason"; fi
}
fresh() { rm -rf "${WORK}/tp"; cp -R "${ROOT}/src/native" "${WORK}/tp"; }
fresh; echo '/* x */' >> "${WORK}/tp/third_party/cjson/cJSON.c"
refused "a changed cJSON.c" "is not the approved file"
fresh; rm "${WORK}/tp/third_party/cjson/LICENSE"
refused "a missing licence file" "is approved but missing"
fresh; echo 'int x;' > "${WORK}/tp/third_party/cjson/cJSON_Utils.c"
refused "an unlisted file" "cJSON_Utils.c is not in"
rebuild() { cmake --build "${WORK}/build" > "${WORK}/log" 2>&1; }
fresh; build "${WORK}/tp" || { cat "${WORK}/log"; fail "unchanged copy"; }
rebuild || { cat "${WORK}/log"; fail "unchanged rebuild"; }
echo '/* x */' >> "${WORK}/tp/third_party/cjson/cJSON.h"
if rebuild; then fail "a plain rebuild compiled a changed header"; fi
fresh; build "${WORK}/tp" || fail "unchanged copy"
echo 'int x;' > "${WORK}/tp/third_party/new.c"
if rebuild; then fail "a plain rebuild ignored an unlisted file"; fi
pass "a plain rebuild checks again: changed header and new file are refused"

# A stripped library cannot be checked, so it must not pass.
if build "${ROOT}/src/native" -DCMAKE_SHARED_LINKER_FLAGS=-s; then fail "a stripped library passed the symbol check"; fi
if grep -q "cannot read the cJSON symbols" "${WORK}/log"; then pass "a library without symbols fails instead of passing unchecked"
else cat "${WORK}/log"; fail "stripped library: wrong reason"; fi

# 32-bit: compile only the assertion line, so no 32-bit C library headers are needed.
{ echo '#include <stddef.h>'; grep '^_Static_assert(sizeof(size_t)' "${ROOT}/src/native/sensor_hal.c"; } > "${WORK}/assert.c"
gcc -std=c11 -fsyntax-only -m64 "${WORK}/assert.c" || fail "the 64-bit assertion fails on 64-bit"
if gcc -std=c11 -fsyntax-only -m32 "${WORK}/assert.c" > "${WORK}/log" 2>&1; then fail "a 32-bit build compiled"; fi
if grep -q "64-bit targets only" "${WORK}/log"; then pass "a 32-bit build does not compile (CVE-2026-16554)"
else cat "${WORK}/log"; fail "32-bit: wrong reason"; fi
echo "ALL CHECKS PASSED"
