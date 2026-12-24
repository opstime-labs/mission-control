#!/usr/bin/env bash
# Local test for ci/scripts/sbom/dtrack-upload.sh against a fake Dependency-Track API (Python,
# localhost only). Covers the paths a live server rarely shows on demand: success (v5 and v4 response
# shapes), processing FAILED, 401, processing that never finishes, and inputs that must be refused.
#
#   ci/tests/dtrack-upload-test.sh        needs bash, curl, python3. No Docker, no network.
#
# What this does NOT cover: a real Dependency-Track. That was run by hand against 5.2.3 from
# infra/control-plane/docker-compose.yml (docs/dependency-track.md, section 6).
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
        if self.path == "/api/v1/vex":   # MCO-85
            open(sys.argv[2] + "/vex.txt", "w").write(body)
            mode = open(sys.argv[2] + "/mode").read().strip()
            if mode == "vex403": return self.send(403, {})
            return self.send(200, {"token": "tok-failed" if mode == "vexfailed" else "tok-v5"})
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
for field in autoCreate isLatest; do
  grep -q "name=\"${field}\"" "${WORK}/last-upload.txt" || fail "form field ${field}"
done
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

# 8. VEX (MCO-85): only for an SBOM with a third-party C library, made from the real .trivyignore.yaml.
[ ! -f "${WORK}/vex.txt" ] || fail "VEX sent for an SBOM without a C library"
ROOT="$(cd "${S}/../.." && pwd)"
NATIVE="${WORK}/sbom/sbom-linux-arm64.cdx.json"; cp "${ROOT}/src/native/third_party/dependencies.cdx.json" "${NATIVE}"
run "${NATIVE}" || { cat "${WORK}/out.txt"; fail "upload with VEX should pass"; }
grep -q '6 "not affected" statement(s) sent and processed' "${WORK}/out.txt" || fail "VEX log line"
python3 -I - "${WORK}/vex.txt" <<'PY' || fail "VEX content"
import json, sys
body = open(sys.argv[1]).read()
assert 'name="project"' in body and "11111111-2222-3333-4444-555555555555" in body
vex = json.loads(body[body.index('{"bomFormat"') if '{"bomFormat"' in body else body.index("{\n"):body.rindex("}") + 1])
assert [c["name"] for c in vex["components"]] == ["cJSON"] and vex["components"][0]["cpe"]
for v in vex["vulnerabilities"]:
    assert v["analysis"]["state"] == "not_affected" and v["analysis"]["justification"] and v["analysis"]["detail"]
    assert v["affects"] == [{"ref": vex["components"][0]["bom-ref"]}]
assert "CVE-2026-67216" in [v["id"] for v in vex["vulnerabilities"]]
PY
IG="${WORK}/ignore.yaml"
sed '0,/expired_at: .*/s//expired_at: 2020-01-01/' "${ROOT}/.trivyignore.yaml" > "${IG}"
TRIVY_IGNOREFILE="${IG}" run "${NATIVE}" || fail "one expired entry should pass"
grep -q '5 "not affected"' "${WORK}/out.txt" || fail "expired entry must not be in the VEX"
pass "VEX: sent for the C library with our reasons, not for other SBOMs, and without expired entries"
for change in '0,/ vex: .*/s// vex: because/' '0,/ vex: .*/{/ vex: /d}' '0,/ statement: .*/s// statement: >-/' '0,/ expired_at: .*/s// expired_at: soon/'; do
  sed "${change}" "${ROOT}/.trivyignore.yaml" > "${IG}"
  if [ "${change#*statement}" != "${change}" ]; then printf '      folded text\n' >> "${IG}"; fi
  TRIVY_IGNOREFILE="${IG}" run "${NATIVE}" && fail "bad ignore file accepted: ${change}"
done
pass "VEX: wrong or missing justification, folded text and a bad date are refused"
echo vex403 > "${WORK}/mode"
run "${NATIVE}" && fail "403 on the VEX must fail"
grep -q "VULNERABILITY_ANALYSIS_UPDATE" "${WORK}/out.txt" || fail "VEX 403 hint"
echo vexfailed > "${WORK}/mode"
run "${NATIVE}" && fail "failed VEX processing must fail"
grep -q "VEX processing FAILED" "${WORK}/out.txt" || fail "VEX FAILED message"
echo v5 > "${WORK}/mode"
pass "VEX: missing permission and failed processing are reported"

# 9. Unreachable server -> exit 1.
DTRACK_URL="http://127.0.0.1:1" run "${AMD}" && fail "unreachable server must fail"
pass "unreachable server: fails"
echo "ALL DTRACK UPLOAD TESTS PASSED"
