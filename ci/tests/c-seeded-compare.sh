#!/usr/bin/env bash
# Planted-bug comparison: which C analysis tool catches which bug class (MCO-52).
# Each tests/c-seeded/bNN_*.c has ONE planted bug, its line(s) marked /* BUG */.
#   static tools  (cppcheck, clang-tidy, gcc -fanalyzer, gcc -Wall -Wextra): a hit counts only if a
#                 finding points at a BUG line (so unrelated noise does not count as "caught")
#   runtime tools (ASan+UBSan, Valgrind as CI runs it): a hit = the tool reports an error running it
#
#   ci/tests/c-seeded-compare.sh [out.md]     needs gcc, cppcheck, clang-tidy, valgrind on PATH
#                                             (the dotnet-builder image has them from r3)
#
#   Optional CodeQL column (MCO-57): set CODEQL=<path to the codeql CLI>. One database of all the
#   planted files is analysed with CODEQL_SUITE (default security-extended, the suite the CodeQL
#   workflow uses); scored like the static tools (a result on a BUG line). Without CODEQL the
#   column is left out (the builder image has no CodeQL). Results are never uploaded anywhere.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="${ROOT}/tests/c-seeded"
OUT="${1:-/dev/stdout}"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

# shellcheck disable=SC2054  # commas are inside single cppcheck arguments
CPPCHECK=(cppcheck --enable=warning,style,performance,portability --inconclusive --std=c11
          --library=posix --suppress=missingIncludeSystem --template='{file}:{line}: {id}: {message}' -q)
# The insecureAPI check flags EVERY memset/memcpy ("use memset_s"): noise, so it is off here.
TIDY_CHECKS='-*,clang-analyzer-*,bugprone-*,cert-*,-clang-analyzer-security.insecureAPI.DeprecatedOrUnsafeBufferHandling'

bug_lines() { grep -n '/\* BUG \*/' "$1" | cut -d: -f1 | paste -sd'|'; }
hit_static() {   # hit_static <file> <log>: a finding on a BUG line?
  local lines; lines="$(bug_lines "$1")"
  grep -Eq "$(basename "$1"):(${lines}):" "$2"
}

CQ_HEAD=""; CQ_SEP=""
if [ -n "${CODEQL:-}" ]; then
  SUITE="${CODEQL_SUITE:-security-extended}"
  # shellcheck disable=SC2016  # writes a script: the variables belong to that script, not to this one
  printf '#!/bin/sh\nset -e\nfor f in *.c; do gcc -std=c11 -g -c "$f" -o "%s/cq-$f.o"; done\n' "${WORK}" > "${WORK}/cq-build.sh"
  chmod +x "${WORK}/cq-build.sh"
  if ! { "${CODEQL}" database create "${WORK}/cqdb" --language=cpp --source-root="${SRC}" \
      --command="${WORK}/cq-build.sh" >/dev/null 2>&1 \
    && "${CODEQL}" database analyze "${WORK}/cqdb" "codeql/cpp-queries:codeql-suites/cpp-${SUITE}.qls" \
      --format=sarif-latest --output="${WORK}/cq.sarif" >/dev/null 2>&1; }; then
    echo "CodeQL run failed" >&2; exit 1
  fi
  # SARIF -> "file:line: rule" lines, the same shape hit_static reads for the other tools.
  python3 -I -c 'import json,sys
for r in json.load(open(sys.argv[1]))["runs"][0]["results"]:
    for loc in r.get("locations", []):
        p = loc["physicalLocation"]
        print("%s:%s: %s" % (p["artifactLocation"]["uri"].split("/")[-1], p["region"]["startLine"], r["ruleId"]))' \
    "${WORK}/cq.sarif" > "${WORK}/codeql.all"
  CQ_HEAD=" CodeQL (${SUITE}) |"; CQ_SEP="---|"
fi

printf '| Planted bug | cppcheck | clang-tidy | gcc -fanalyzer | gcc -Wall -Wextra | ASan+UBSan | Valgrind |%s\n' "${CQ_HEAD}" > "${OUT}"
printf '|---|---|---|---|---|---|---|%s\n' "${CQ_SEP}" >> "${OUT}"
declare -A TOTAL=()
for f in "${SRC}"/b*.c; do
  b="$(basename "${f}" .c)"
  cwe="$(sed -n '1s#^/\* \(CWE-[0-9/]*\).*#\1#p' "${f}")"
  row=()
  ( cd "${SRC}" && "${CPPCHECK[@]}" "$(basename "${f}")" ) > "${WORK}/${b}.cppcheck" 2>&1
  ( cd "${SRC}" && clang-tidy --quiet "$(basename "${f}")" --checks="${TIDY_CHECKS}" -- -std=c11 ) \
      > "${WORK}/${b}.tidy" 2>&1
  ( cd "${SRC}" && gcc -std=c11 -fanalyzer -c "$(basename "${f}")" -o /dev/null ) > "${WORK}/${b}.analyzer" 2>&1
  ( cd "${SRC}" && gcc -std=c11 -Wall -Wextra -O2 -c "$(basename "${f}")" -o /dev/null ) > "${WORK}/${b}.wall" 2>&1
  for t in cppcheck tidy analyzer wall; do
    if hit_static "${f}" "${WORK}/${b}.${t}"; then row+=("yes"); TOTAL[$t]=$(( ${TOTAL[$t]:-0} + 1 )); else row+=("-"); fi
  done
  # Runtime: same flags as the build-stage gates (dotnet-build-test.sh).
  if gcc -g -O1 -std=c11 -fsanitize=address,undefined -fno-omit-frame-pointer "${f}" -o "${WORK}/${b}.asan" 2>/dev/null \
     && ! ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1 "${WORK}/${b}.asan" >"${WORK}/${b}.asan.log" 2>&1 \
     && grep -Eq 'ERROR: (Address|Leak)Sanitizer|runtime error' "${WORK}/${b}.asan.log"; then
    row+=("yes"); TOTAL[asan]=$(( ${TOTAL[asan]:-0} + 1 ))
  else row+=("-"); fi
  gcc -g -O0 -std=c11 "${f}" -o "${WORK}/${b}.vg" 2>/dev/null
  valgrind -q --leak-check=full --show-leak-kinds=all --errors-for-leak-kinds=all --error-exitcode=99 \
    "${WORK}/${b}.vg" >"${WORK}/${b}.vg.log" 2>&1
  if grep -q 'stack smashing detected' "${WORK}/${b}.vg.log"; then
    row+=("SSP")   # gcc's stack protector aborted the program; Valgrind itself saw nothing
  elif grep -Eq 'Invalid (read|write|free)|uninitialised|definitely lost|Mismatched free' "${WORK}/${b}.vg.log"; then
    row+=("yes"); TOTAL[vg]=$(( ${TOTAL[vg]:-0} + 1 ))
  else row+=("-"); fi
  if [ -n "${CODEQL:-}" ]; then
    if hit_static "${f}" "${WORK}/codeql.all"; then row+=("yes"); TOTAL[cq]=$(( ${TOTAL[cq]:-0} + 1 )); else row+=("-"); fi
    printf '| %s (%s) | %s | %s | %s | %s | %s | %s | %s |\n' "${b#b??_}" "${cwe}" "${row[@]}" >> "${OUT}"
  else
    printf '| %s (%s) | %s | %s | %s | %s | %s | %s |\n' "${b#b??_}" "${cwe}" "${row[@]}" >> "${OUT}"
  fi
done
n=$(find "${SRC}" -maxdepth 1 -name "b*.c" | wc -l)
CQ_TOTAL=""; [ -n "${CODEQL:-}" ] && CQ_TOTAL=" ${TOTAL[cq]:-0} |"
printf '| **Caught (of %d)** | %d | %d | %d | %d | %d | %d |%s\n' "${n}" "${TOTAL[cppcheck]:-0}" "${TOTAL[tidy]:-0}" \
  "${TOTAL[analyzer]:-0}" "${TOTAL[wall]:-0}" "${TOTAL[asan]:-0}" "${TOTAL[vg]:-0}" "${CQ_TOTAL}" >> "${OUT}"
if [ -n "${KEEP_LOGS:-}" ]; then mkdir -p "${KEEP_LOGS}" && cp "${WORK}"/*.{cppcheck,tidy,analyzer,wall,asan.log,vg.log} "${WORK}"/codeql.all "${KEEP_LOGS}/" 2>/dev/null; fi
