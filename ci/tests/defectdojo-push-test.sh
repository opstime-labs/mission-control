#!/usr/bin/env bash
# Local test for ci/scripts/traceability/defectdojo-push.sh against a fake DefectDojo API (Python,
# localhost only): which report goes to which parser and test, the run metadata on every push, the
# ShellCheck json1 -> list conversion, missing reports, refused and unreachable servers, bad input.
#
#   ci/tests/defectdojo-push-test.sh        needs bash, curl, python3. No Docker, no network.
#
# What this does NOT cover: a real DefectDojo. That was run by hand against 3.6.100 from
# infra/defectdojo/compose.yml (docs/defectdojo.md, section 6).
set -euo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)"
WORK="$(mktemp -d)"; PORT="${TEST_DEFECTDOJO_PORT:-18092}"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "${WORK}/fake.py" <<'PY'
import email, email.policy, json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
KEY = "dd_test_KEY123"
calls = []
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body):
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Authorization") != "Token " + KEY:
            return self.send(403, {"detail": "Invalid token."})
        if self.path != "/api/v2/reimport-scan/":
            return self.send(404, {})
        msg = email.message_from_bytes(b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + raw,
                                       policy=email.policy.HTTP)
        rec = {}
        for part in msg.iter_parts():
            name = part.get_param("name", header="content-disposition")
            body = part.get_payload(decode=True).decode(errors="replace")
            if part.get_filename():
                rec["file_name"], rec["file_body"] = part.get_filename(), body
            else:
                rec[name] = body
        calls.append(rec)
        json.dump(calls, open(sys.argv[2] + "/calls.json", "w"))
        if rec["scan_type"] == "ZAP Scan" and open(sys.argv[2] + "/mode").read().strip() == "refuse-zap":
            return self.send(400, {"scan_type": ["bad report"]})
        n = len(calls)
        stats = {"after": {"total": {"active": n}}}
        if n % 2 == 0:
            z = {"total": {"total": 0}}
            stats["delta"] = {"created": {"total": {"total": 1}}, "closed": {"total": {"total": 2}},
                              "reactivated": z, "untouched": z}
        self.send(201, {"test_id": 100 + n, "product_id": 7, "statistics": stats})
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
echo ok > "${WORK}/mode"
python3 -I "${WORK}/fake.py" "${PORT}" "${WORK}" &
SRV=$!
trap 'kill "${SRV}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break; sleep 0.1; done

# A fake run: reports where the CI tools put them (GitHub layout: ci-artifacts/<name>-report).
R="${WORK}/run"; A="${R}/ci-artifacts"
mkdir -p "${A}"/{secret-scan-report,iac-scan-report,vuln-scan-report,lint-scan-report,image-scan-report,dast-reports,sonarqube}
echo '[]' > "${A}/secret-scan-report/gitleaks-report.json"
echo '{"Results":[]}' > "${A}/iac-scan-report/iac-full.json"
echo '{"Results":[]}' > "${A}/vuln-scan-report/vuln-full.json"
echo '[]' > "${A}/lint-scan-report/hadolint-full.json"
echo '{"comments":[{"file":"a.sh","line":3,"level":"style","code":2086,"message":"Double quote"}]}' > "${A}/lint-scan-report/shellcheck-full.json"
for f in digest-linux-amd64 digest-linux-arm64 candidate-linux-amd64; do echo '{"Results":[]}' > "${A}/image-scan-report/${f}.json"; done
D="sha256:$(printf 'a%.0s' $(seq 1 64))"
printf '{"ArtifactName":"nexus.homelab.local:8082/mc/gw@%s","Results":[{"Target":"nexus.homelab.local:8082/mc/gw:12-abc@%s (ubuntu 24.04)"}]}' "$D" "$D" > "${A}/image-scan-report/digest-linux-amd64.json"
echo 'RESULT: PASS' > "${A}/image-scan-report/digest-linux-amd64-gate.txt"
echo '<OWASPZAPReport/>' > "${A}/dast-reports/zap-baseline-report.xml"
echo '{}' > "${A}/dast-reports/zap-baseline-report.json"
echo '{"paging":{},"components":[],"issues":[],"hotspots":[]}' > "${A}/sonarqube/sonarqube-api.json"
MAP=(secret-scan="${A}/secret-scan-report" iac-scan="${A}/iac-scan-report" vuln-scan="${A}/vuln-scan-report"
     lint-scan="${A}/lint-scan-report" licence-scan="${A}/licence-scan-report" image-scan="${A}/image-scan-report"
     dast-reports="${A}/dast-reports" sonarqube="${A}/sonarqube")
export DEFECTDOJO_URL="http://127.0.0.1:${PORT}" DEFECTDOJO_API_KEY="dd_test_KEY123"
export CI_TOOL=GitHub BRANCH=main RUN_ID=77 TARGET_RELEASE_TAG=v9.9.9 GIT_COMMIT_FULL=abcabcabcabcabcabcabcabcabcabcabcabcabca
run() { (cd "${R}" && "${S}/traceability/defectdojo-push.sh" "$@") > "${WORK}/out.txt" 2>&1; }
calls() { python3 -I -c "import json,sys; c=json.load(open('${WORK}/calls.json')); print(eval(sys.argv[1]))" "$1"; }

# 1. Every present report pushed once, to the right parser and test title.
run "${MAP[@]}" || { cat "${WORK}/out.txt"; fail "push should pass"; }
[ "$(calls 'len(c)')" = 9 ] || { cat "${WORK}/out.txt"; fail "expected 9 uploads, got $(calls 'len(c)')"; }
EXPECT="Gitleaks Scan|gitleaks (git history)
Trivy Scan|Trivy IaC (config)
Trivy Scan|Trivy dependencies (NuGet lock files)
Hadolint Dockerfile check|hadolint (Dockerfiles)
ShellCheck Scan|ShellCheck (ci and infra scripts)
ZAP Scan|ZAP baseline (SIL ingress)
SonarQube Scan|SonarQube (open issues + hotspots)
Trivy Scan|Trivy image linux/amd64
Trivy Scan|Trivy image linux/arm64"
[ "$(calls '"\n".join(x["scan_type"]+"|"+x["test_title"] for x in c)')" = "${EXPECT}" ] || fail "parser/test mapping"
[ "$(calls 'any("candidate" in x["file_name"] or "gate" in x["file_name"] for x in c)')" = False ] || fail "candidate or gate file pushed"
pass "9 reports -> 9 tests: right parser and title; pushed digest per platform only (no candidate, no gate file)"

# 2. Run metadata and reimport settings on every push.
[ "$(calls 'all(x["engagement_name"]=="CI GitHub main" and x["product_name"]=="mission-control" and x["product_type_name"]=="MissionControl" and x["version"]=="v9.9.9" and x["build_id"]=="77" and x["branch_tag"]=="main" and x["commit_hash"].startswith("abcabcabcabc") and x["auto_create_context"]=="true" and x["close_old_findings"]=="true" and x["verified"]=="false" for x in c)')" = True ] || fail "metadata"
pass "engagement 'CI GitHub main', version/build/commit/branch, auto-create, close_old_findings, not verified"

# 3. ShellCheck json1 sent as the plain list DefectDojo reads.
calls '[x["file_body"] for x in c if x["scan_type"]=="ShellCheck Scan"][0]' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); assert isinstance(d,list) and d[0]["code"]==2086' || fail "shellcheck conversion"
pass "ShellCheck json1 {comments:[...]} -> list"

# 3b. Image targets sent without tag or digest (else every new build re-opens every CVE).
[ "$(calls '[x["file_body"] for x in c if x["test_title"]=="Trivy image linux/amd64"][0]')" = '{"ArtifactName": "nexus.homelab.local:8082/mc/gw", "Results": [{"Target": "nexus.homelab.local:8082/mc/gw (ubuntu 24.04)"}]}' ] || fail "image target not normalised"
pass "image target: registry port kept, tag and digest stripped"

# 4. Summary file and log: stats, missing licence report, link; key never written.
grep -q "test 101: 1 active (new test)" "${WORK}/out.txt" || fail "new-test stats line"
grep -q "test 102: 2 active (new 1, closed 2" "${WORK}/out.txt" || fail "delta stats line"
grep -q "licence-scan/licence-full.json" "${R}/defectdojo/defectdojo-push.txt" || fail "missing report not listed"
grep -q "/product/7/finding/open" "${R}/defectdojo/defectdojo-push.txt" || fail "product link"
grep -rq "${DEFECTDOJO_API_KEY}" "${WORK}/out.txt" "${R}/defectdojo/" && fail "API key printed"
pass "summary: per-test stats, missing reports listed, product link; key not in log or summary"

# 5. One refused report -> exit 1, the others still pushed.
echo refuse-zap > "${WORK}/mode"; rm -f "${WORK}/calls.json"
if run "${MAP[@]}"; then fail "refused report should fail the step"; fi
grep -q "FAILED   ZAP baseline (SIL ingress): HTTP 400" "${R}/defectdojo/defectdojo-push.txt" || fail "refusal not in summary"
grep -q "OK       Trivy image linux/arm64" "${R}/defectdojo/defectdojo-push.txt" || fail "later reports not pushed"
echo ok > "${WORK}/mode"
pass "one refused report: exit 1, listed as FAILED, the rest still pushed"

# 6. Wrong key, unreachable server.
if DEFECTDOJO_API_KEY=deadbeef run secret-scan="${A}/secret-scan-report"; then fail "wrong key should fail"; fi
grep -q "403: API key wrong" "${WORK}/out.txt" || fail "403 hint"
if DEFECTDOJO_URL="http://127.0.0.1:1" run secret-scan="${A}/secret-scan-report"; then fail "unreachable should fail"; fi
grep -q "no answer from" "${R}/defectdojo/defectdojo-push.txt" || fail "unreachable not in summary"
pass "wrong key (403 + hint) and unreachable server: exit 1"

# 7. Bad input refused before any request.
for bad in 'DEFECTDOJO_API_KEY=abc"def' 'BRANCH=main;rm' 'DEFECTDOJO_TIMEOUT=soon'; do
  rc=0; env "${bad}" "${S}/traceability/defectdojo-push.sh" secret-scan="${A}/secret-scan-report" > /dev/null 2>&1 || rc=$?
  [ "${rc}" = 2 ] || fail "${bad%%=*} with bad value should exit 2 (got ${rc})"
done
rc=0; "${S}/traceability/defectdojo-push.sh" ../etc=/etc > /dev/null 2>&1 || rc=$?; [ "${rc}" = 2 ] || fail "bad report name"
rc=0; env -u DEFECTDOJO_API_KEY "${S}/traceability/defectdojo-push.sh" > /dev/null 2>&1 || rc=$?; [ "${rc}" != 0 ] || fail "missing key"
pass "quote in key, ';' in branch, non-numeric timeout, bad report name, missing key: refused"

echo "All defectdojo-push tests passed."
