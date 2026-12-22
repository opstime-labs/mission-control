#!/usr/bin/env bash
# Local test for ci/scripts/sbom/dtrack-upload.sh against a fake Dependency-Track API (Python,
# localhost only). Covers the paths a live server rarely shows on demand: success (v5 and v4 response
# shapes), processing FAILED, 401, processing that never finishes, and inputs that must be refused.
#
#   ci/tests/dtrack-upload-test.sh        needs bash, curl, python3. No Docker, no network.
#
# What this does NOT cover: a real Dependency-Track. That was run by hand against 5.2.3 from
# infra/control-plane/docker-compose.yml (docs/dependency-track.md, section 5).
set -euo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)"
WORK="$(mktemp -d)"; PORT="${TEST_DTRACK_PORT:-18091}"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "${WORK}/fake.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
KEY = "odt_test_KEY123"
state = {"polls": 0}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body):
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def authed(self):
        if self.headers.get("X-Api-Key") != KEY:
            self.send(401, {"error": "unauthorized"}); return False
        return True
    def do_POST(self):
        if not self.authed(): return
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode(errors="replace")
        open(sys.argv[2] + "/last-upload.txt", "w").write(body)
        if "projectName" not in body or "CycloneDX" not in body:
            return self.send(400, {"error": "bad request"})
        mode = open(sys.argv[2] + "/mode").read().strip()
        if mode == "v4":
            return self.send(200, {"token": "tok-" + mode})
        self.send(200, {"token": "tok-" + mode, "projectUuid": "11111111-2222-3333-4444-555555555555"})
    def do_PUT(self):
        if not self.authed(): return
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode(errors="replace")
        open(sys.argv[2] + "/props.txt", "a").write(self.path + " " + body + "\n")
        mode = open(sys.argv[2] + "/mode").read().strip()
        if mode == "prop403": return self.send(403, {})
        if mode == "prop409": return self.send(409, {})
        self.send(201, json.loads(body))
    def do_GET(self):
        if not self.authed(): return
        p = self.path
        if p.startswith("/api/v1/event/token/"):
            mode = p.rsplit("-", 1)[-1]
            state["polls"] += 1
            if mode == "hang": return self.send(200, {"processing": True, "status": "RUNNING"})
            if state["polls"] % 2 == 1: return self.send(200, {"processing": True, "status": "PENDING"})
            if mode == "failed": return self.send(200, {"processing": False, "status": "FAILED"})
            if mode == "v4": return self.send(200, {"processing": False})
            return self.send(200, {"processing": False, "status": "COMPLETED"})
        if p.startswith("/api/v1/project/lookup"):
            return self.send(200, {"uuid": "99999999-2222-3333-4444-555555555555"})
        if p.startswith("/api/v1/metrics/project/"):
            return self.send(200, {"components": 3, "critical": 1, "high": 2, "medium": 0, "low": 0, "unassigned": 0})
        self.send(404, {})
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
echo v5 > "${WORK}/mode"
python3 -I "${WORK}/fake.py" "${PORT}" "${WORK}" &
SRV=$!
trap 'kill "${SRV}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break; sleep 0.1; done

mkdir -p "${WORK}/sbom"
printf '{"bomFormat":"CycloneDX","specVersion":"1.6","components":[{"name":"a"},{"name":"b"},{"name":"c"}]}' > "${WORK}/sbom/sbom-linux-amd64.cdx.json"
printf '{"spdxVersion":"SPDX-2.3"}' > "${WORK}/sbom/sbom-spdx.json"
export DTRACK_URL="http://127.0.0.1:${PORT}" DTRACK_API_KEY="odt_test_KEY123" DTRACK_UI_URL="http://ui.test"
run() { "${S}/sbom/dtrack-upload.sh" sensor-gateway v1.2.3 "$@" > "${WORK}/out.txt" 2>&1; }
AMD="${WORK}/sbom/sbom-linux-amd64.cdx.json"

# 1. v5 success: project name from the file name, waits for COMPLETED, prints findings and link.
run "${AMD}" || { cat "${WORK}/out.txt"; fail "v5 upload should pass"; }
grep -q "project sensor-gateway-linux-amd64 v1.2.3" "${WORK}/out.txt" || fail "project name/version"
grep -q "critical 1, high 2" "${WORK}/out.txt" || fail "findings summary"
grep -q "http://ui.test/projects/11111111-" "${WORK}/out.txt" || fail "UI link"
grep -q 'name="autoCreate"' "${WORK}/last-upload.txt" && grep -q 'name="isLatest"' "${WORK}/last-upload.txt" || fail "form fields"
grep -q "odt_test_KEY123" "${WORK}/out.txt" && fail "API key printed in the log"
pass "v5 upload: project per SBOM, waited for COMPLETED, findings + link logged, key not logged"

# 2. v4 shape: no projectUuid, no status -> project looked up, still passes.
echo v4 > "${WORK}/mode"
run "${AMD}" || { cat "${WORK}/out.txt"; fail "v4 upload should pass"; }
grep -q "http://ui.test/projects/99999999-" "${WORK}/out.txt" || fail "v4 lookup"
pass "v4 response shape: project UUID looked up"

# 3. Processing FAILED -> exit 1.
echo failed > "${WORK}/mode"
run "${AMD}" && fail "FAILED processing must fail"
grep -q "processing FAILED" "${WORK}/out.txt" || fail "FAILED message"
pass "processing FAILED: refused"

# 4. Never finishes -> timeout -> exit 1.
echo hang > "${WORK}/mode"
DTRACK_TIMEOUT=4 run "${AMD}" && fail "hung processing must fail"
grep -q "processing TIMEOUT" "${WORK}/out.txt" || fail "timeout message"
pass "processing never finishes: TIMEOUT after DTRACK_TIMEOUT"

# 5. Wrong key -> 401 with a hint, exit 1.
echo v5 > "${WORK}/mode"
DTRACK_API_KEY=odt_wrong run "${AMD}" && fail "wrong key must fail"
grep -q "HTTP 401" "${WORK}/out.txt" || fail "401 message"
pass "wrong API key: HTTP 401 reported"

# 6. Inputs refused before any request.
run "${WORK}/sbom/sbom-spdx.json" && fail "non-CycloneDX must be refused"
grep -q "not a CycloneDX JSON BOM" "${WORK}/out.txt" || fail "format message"
DTRACK_API_KEY='abc" -o /tmp/x' run "${AMD}" && fail "key with quotes must be refused"
DTRACK_API_KEY='' run "${AMD}" && fail "missing key must be refused"
"${S}/sbom/dtrack-upload.sh" 'bad name' v1 "${AMD}" >/dev/null 2>&1 && fail "project name with a space must be refused"
pass "refused: SPDX input, key that could break the curl config, missing key, bad project name"

# 7. DefectDojo link (MCO-66): with an engagement id, two project properties per version.
echo v5 > "${WORK}/mode"; rm -f "${WORK}/props.txt"
DTRACK_DEFECTDOJO_ENGAGEMENT_ID=3 run "${AMD}" || { cat "${WORK}/out.txt"; fail "link should pass"; }
grep -q '/api/v1/project/11111111-2222-3333-4444-555555555555/property .*"propertyName":"defectdojo.engagementId","propertyValue":"3"' "${WORK}/props.txt" || fail "engagementId property"
grep -q '"propertyName":"defectdojo.testTitle","propertyValue":"Dependency-Track sensor-gateway-linux-amd64 v1.2.3"' "${WORK}/props.txt" || fail "testTitle property"
grep -q '"propertyName":"defectdojo.verified","propertyValue":"false","propertyType":"BOOLEAN"' "${WORK}/props.txt" || fail "verified=false property"
echo prop409 > "${WORK}/mode"
DTRACK_DEFECTDOJO_ENGAGEMENT_ID=3 run "${AMD}" || fail "409 (already linked) should pass"
echo prop403 > "${WORK}/mode"
DTRACK_DEFECTDOJO_ENGAGEMENT_ID=3 run "${AMD}" && fail "403 on link must fail"
grep -q "PORTFOLIO_MANAGEMENT_CREATE" "${WORK}/out.txt" || fail "403 hint"
DTRACK_DEFECTDOJO_ENGAGEMENT_ID='3;x' run "${AMD}" && fail "non-numeric engagement id must be refused"
rm -f "${WORK}/props.txt"; echo v5 > "${WORK}/mode"
run "${AMD}" || fail "upload without engagement id"
[ ! -f "${WORK}/props.txt" ] || fail "properties set without an engagement id"
pass "DefectDojo link: engagementId + per-release testTitle + verified=false set; 409 = already linked; 403 hint; no id = no link"

# 7. Unreachable server -> exit 1.
DTRACK_URL="http://127.0.0.1:1" run "${AMD}" && fail "unreachable server must fail"
pass "unreachable server: fails"
echo "ALL DTRACK UPLOAD TESTS PASSED"
