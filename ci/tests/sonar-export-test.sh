#!/usr/bin/env bash
# Local test for ci/scripts/traceability/sonar-export.sh against a fake SonarQube Web API (Python,
# localhost only): paging, the merged file shape DefectDojo's "SonarQube Scan" parser detects, the
# normalisation (missing text fields, hotspot messageFormattings), refusals, token never printed.
#
#   ci/tests/sonar-export-test.sh        needs bash, python3. No Docker, no network.
#
# Not covered here: a real SonarQube. That was run by hand against 26.12 (docs/defectdojo.md, section 6).
set -euo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)"
WORK="$(mktemp -d)"; PORT="${TEST_SONAR_PORT:-19000}"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "${WORK}/fake.py" <<'PY'
import json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
TOKEN = "sq_test_READ1"
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body):
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.headers.get("Authorization") != "Bearer " + TOKEN:
            return self.send(401, {"errors": [{"msg": "unauthorized"}]})
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query))
        open(sys.argv[2] + "/queries.txt", "a").write(self.path + "\n")
        p, ps = int(q["p"]), int(q["ps"])
        if u.path == "/api/issues/search":
            total = 3
            keys = list(range(total))[(p - 1) * ps:p * ps]
            issues = [{"key": f"I{k}", "rule": "csharpsquid:S1", "component": f"proj:f{k}.cs", "project": "proj",
                       "type": ["BUG", "VULNERABILITY", "CODE_SMELL"][k], "severity": "MAJOR", "status": "OPEN",
                       "message": None if k == 2 else "m", "creationDate": "2026-12-01T00:00:00+0000"} for k in keys]
            return self.send(200, {"paging": {"pageIndex": p, "pageSize": ps, "total": total}, "issues": issues,
                                   "components": [{"key": f"proj:f{k}.cs", "path": f"f{k}.cs"} for k in keys]})
        if u.path == "/api/hotspots/search":
            hs = [{"key": "H1", "component": "proj:h.cs", "project": "proj", "securityCategory": "weak-cryptography",
                   "vulnerabilityProbability": "LOW", "status": "TO_REVIEW", "line": 4, "message": "check",
                   "ruleKey": "csharpsquid:S4790", "messageFormattings": [{"start": 0, "end": 5, "type": "CODE"}]}]
            return self.send(200, {"paging": {"pageIndex": 1, "pageSize": 500, "total": 1}, "hotspots": hs,
                                   "components": [{"key": "proj:h.cs"}]})
        self.send(404, {})
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 -I "${WORK}/fake.py" "${PORT}" "${WORK}" &
SRV=$!
trap 'kill "${SRV}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT
for _ in $(seq 1 50); do python3 -I -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])))" "${PORT}" 2>/dev/null && break; sleep 0.1; done

export SONAR_HOST_URL="http://127.0.0.1:${PORT}" SONAR_PROJECT_KEY=proj SONAR_READ_TOKEN=sq_test_READ1
OUT="${WORK}/out"; F="${OUT}/sonarqube-api.json"
j() { python3 -I -c "import json,sys; d=json.load(open('${F}')); print(eval(sys.argv[1]))" "$1"; }

# 1. Issues + hotspots in one file with the keys the parser detects (paging, components, issues).
"${S}/traceability/sonar-export.sh" "${OUT}" > "${WORK}/log.txt" 2>&1 || { cat "${WORK}/log.txt"; fail "export should pass"; }
[ "$(j 'bool(d["paging"]) and bool(d["components"]) and len(d["issues"]) == 3 and len(d["hotspots"]) == 1')" = True ] || fail "file shape"
grep -q "resolved=false" "${WORK}/queries.txt" || fail "open issues only"
grep -q "status=TO_REVIEW" "${WORK}/queries.txt" || fail "hotspots to review only"
grep -q '3 open issue(s) {"BUG": 1, "CODE_SMELL": 1, "VULNERABILITY": 1}, 1 hotspot' "${WORK}/log.txt" || fail "log summary"
pass "3 open issues + 1 hotspot to review in one file (paging, components, issues, hotspots)"

# 2. Normalised for the parser.
[ "$(j 'd["issues"][2]["message"] == "" and "messageFormattings" not in d["hotspots"][0]')" = True ] || fail "normalisation"
pass "missing message -> \"\"; hotspot messageFormattings dropped (DefectDojo 3.6.100 answers 500 on it)"

# 3. Paging: a page size smaller than the total still collects everything.
grep -q "PAGE, CAP = 500, 10000" "${S}/traceability/sonar-export.sh" || fail "page size line moved: update this test"
sed 's/PAGE, CAP = 500, 10000/PAGE, CAP = 2, 10000/' "${S}/traceability/sonar-export.sh" > "${WORK}/small-page.sh"
: > "${WORK}/queries.txt"
bash "${WORK}/small-page.sh" "${OUT}" > /dev/null 2>&1 || fail "paged export"
[ "$(j 'len(d["issues"])')" = 3 ] || fail "paging: issue count"
grep -q "p=2&ps=2" "${WORK}/queries.txt" || fail "paging: second request"
pass "paging: page size 2, total 3 -> two requests, 3 issues"

# 4. Wrong token -> exit 1 with a hint; token never in the output.
if SONAR_READ_TOKEN=wrong "${S}/traceability/sonar-export.sh" "${OUT}" > "${WORK}/log.txt" 2>&1; then fail "wrong token should fail"; fi
grep -q "HTTP 401 (token wrong or expired)" "${WORK}/log.txt" || fail "401 hint"
grep -q "sq_test_READ1" "${WORK}/log.txt" && fail "token printed"
pass "wrong token: exit 1, 401 hint; token not printed"

# 5. Bad input.
rc=0; SONAR_PROJECT_KEY='proj;x' "${S}/traceability/sonar-export.sh" "${OUT}" > /dev/null 2>&1 || rc=$?; [ "${rc}" = 2 ] || fail "bad project key"
rc=0; env -u SONAR_READ_TOKEN "${S}/traceability/sonar-export.sh" "${OUT}" > /dev/null 2>&1 || rc=$?; [ "${rc}" != 0 ] || fail "missing token"
pass "bad project key and missing token refused"
echo "All sonar-export tests passed."
