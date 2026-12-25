#!/usr/bin/env bash
# Local test for ci/scripts/traceability/gitlab-findings-to-junit.py (MCO-91). Needs python3 only.
#   ci/tests/gitlab-findings-junit-test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
cd "${WORK}"
convert() { python3 -I "${ROOT}/ci/scripts/traceability/gitlab-findings-to-junit.py" out "$@"; }
# cases <file>: "<passed|failure|error>|<name>|<file>" per test
cases() {
  python3 -I -c 'import sys, xml.etree.ElementTree as ET
for c in ET.parse(sys.argv[1]).getroot().iter("testcase"):
    kind = c[0].tag if len(c) else "passed"
    print(kind, c.get("name"), c.get("file", ""), sep="|")' "$1"
}

cat > sast.json <<'JSON'
{"vulnerabilities": [
 {"name": "Race <open> & \"use\" \u0001", "severity": "Medium", "description": "Check ]]> first.",
  "location": {"file": "src/a.c", "start_line": 26}, "identifiers": [{"type": "semgrep_id", "name": "open-1"}, {"type": "cwe", "name": "CWE-362"}]},
 {"name": "SQL injection", "severity": "High", "location": {"file": "b.py", "start_line": 5}, "identifiers": []},
 {"name": "SQL injection", "severity": "High", "location": {"file": "b.py", "start_line": 5}, "identifiers": []}],
 "scan": {"type": "sast", "status": "success"}}
JSON
cat > secrets.json <<'JSON'
{"vulnerabilities": [
 {"name": "Planted token", "severity": "Critical", "description": "PLANTED-VALUE", "raw_source_code_extract": "PLANTED-VALUE",
  "location": {"file": "planted/place.env", "start_line": 7}, "identifiers": [{"type": "gitleaks_rule_id", "name": "Gitleaks rule ID planted-token", "value": "planted-token"}]}],
 "scan": {"type": "secret_detection", "status": "success"}}
JSON

# 1. Findings: one failed test each, highest severity first, exit 0.
convert sast=sast.json secrets=secrets.json > log.txt || fail "findings changed the exit code"
want='failure|High: SQL injection (b.py:5)|b.py
failure|High: SQL injection (b.py:5) #2|b.py
failure|Medium: Race <open> & "use" ? (src/a.c:26)|src/a.c'
[ "$(cases out/sast.xml)" = "${want}" ] || fail "SAST tests: $(cases out/sast.xml)"
grep -q "CWE-362" out/sast.xml || fail "CWE missing"
pass "each SAST finding is a failed test with its place; two alike both stay; odd characters are safe"

# 2. A secret: the rule only. No value, no file, no line, in the report or in the log.
[ "$(cases out/secrets.xml)" = "failure|Critical: possible secret, Gitleaks rule ID planted-token|" ] || fail "secret test: $(cases out/secrets.xml)"
if grep -rqE "PLANTED-VALUE|planted/place|place\.env" out log.txt; then fail "the secret or its place is in the output"; fi
pass "a secret shows its rule, not its value or place"

# 3. No findings: one passed test, not an empty tab.
echo '{"vulnerabilities": [], "scan": {"type": "secret_detection", "status": "success"}}' > clean.json
convert secrets=clean.json > /dev/null || fail "clean scan: exit code"
[ "$(cases out/secrets.xml)" = "passed|No findings|" ] || fail "clean scan: $(cases out/secrets.xml)"
pass "a clean scan is one passed test"

# 4. No proof that the scan finished: a test error and exit 1, never "No findings".
echo '{"vulnerabilities": [' > cut.json
echo '{"vulnerabilities": [], "scan": {"type": "sast", "status": "failure"}}' > failed.json
echo '{"scan": {"type": "sast", "status": "success"}}' > nolist.json
for f in absent.json cut.json failed.json nolist.json clean.json; do   # clean.json: the other scan's report
  rm -rf out
  if convert "sast=${f}" > /dev/null; then fail "${f}: exit 0"; fi
  [ "$(cases out/sast.xml)" = "error|Scan report is complete|" ] || fail "${f}: $(cases out/sast.xml)"
done
pass "missing, cut off, failed, incomplete and wrong reports are errors"

# 5. One bad report does not hide the other scan.
rm -rf out
if convert sast=absent.json secrets=secrets.json > /dev/null; then fail "one bad report: exit 0"; fi
[ -s out/secrets.xml ] || fail "one bad report hid the other scan"
if convert > /dev/null 2>&1 || convert other=x > /dev/null 2>&1; then fail "bad arguments accepted"; fi
pass "scans are independent; bad arguments are refused"
echo "All GitLab findings tests passed."
