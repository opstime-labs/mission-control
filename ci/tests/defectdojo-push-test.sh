#!/usr/bin/env bash
# Local test for ci/scripts/traceability/defectdojo-push.sh against a fake DefectDojo API (Python,
# localhost only): which report goes to which parser and test, the run metadata on every push, the
# ShellCheck json1 -> list conversion, the C reports -> SARIF, CodeQL, missing reports, refused and unreachable servers, bad input.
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
mkdir -p "${A}"/{secret-scan-report,iac-scan-report,vuln-scan-report,lint-scan-report,image-scan-report,dast-reports,sonarqube,native-scan-report,codeql,gitlab-sast}
echo '[]' > "${A}/secret-scan-report/gitleaks-report.json"
echo '{"Results":[]}' > "${A}/iac-scan-report/iac-full.json"
echo '{"Results":[]}' > "${A}/vuln-scan-report/vuln-full.json"
echo '{"Results":[]}' > "${A}/vuln-scan-report/native-full.json"
echo '[]' > "${A}/lint-scan-report/hadolint-full.json"
echo '{"comments":[{"file":"a.sh","line":3,"level":"style","code":2086,"message":"Double quote"}]}' > "${A}/lint-scan-report/shellcheck-full.json"
for f in digest-linux-amd64 digest-linux-arm64 candidate-linux-amd64; do echo '{"Results":[]}' > "${A}/image-scan-report/${f}.json"; done
D="sha256:$(printf 'a%.0s' $(seq 1 64))"
printf '{"ArtifactName":"nexus.homelab.local:8082/mc/gw@%s","Results":[{"Target":"nexus.homelab.local:8082/mc/gw:12-abc@%s (ubuntu 24.04)"}]}' "$D" "$D" > "${A}/image-scan-report/digest-linux-amd64.json"
echo 'RESULT: PASS' > "${A}/image-scan-report/digest-linux-amd64-gate.txt"
echo '<OWASPZAPReport/>' > "${A}/dast-reports/zap-baseline-report.xml"
echo '{}' > "${A}/dast-reports/zap-baseline-report.json"
echo '{"paging":{},"components":[],"issues":[],"hotspots":[]}' > "${A}/sonarqube/sonarqube-api.json"
# The C gate's reports, as native-static-analysis.sh writes them (shapes from cppcheck 2.13,
# clang-tidy 18 and gcc 13 on a planted bug): header, finding lines, notes and source excerpts.
N="${A}/native-scan-report"
cat > "${N}/cppcheck.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<results version="2"><cppcheck version="2.13.0"/><errors>
<error id="memleak" severity="error" msg="Memory leak: p" verbose="Memory leak: p" cwe="401" file0="src/native/sensor_hal.c">
<location file="src/native/sensor_hal.c" line="38" column="50"/></error>
<error id="unusedAllocatedMemory" severity="style" msg="Unused" verbose="Variable p is never used." cwe="563" file0="src/native/sensor_hal.c">
<location file="src/native/sensor_hal.c" line="38" column="32"/></error>
</errors></results>
XML
cat > "${N}/clang-tidy.txt" <<'TXT'
# tool:    Ubuntu LLVM version 18.1.3
# files:   src/native/sensor_hal.c src/native/test_sensor_hal.c
# ----
/workspace/src/native/sensor_hal.c:33:5: error: Call to function 'strcpy' is insecure. CWE-119 [clang-analyzer-security.insecureAPI.strcpy,-warnings-as-errors]
   33 |     strcpy(tag, "HAL01");
/workspace/src/native/sensor_hal.c:33:5: note: Call to function 'strcpy' is insecure. CWE-119
# ----
RESULT: FAIL, 2 finding line(s) (exit 1)
TXT
cat > "${N}/gcc-analyzer.txt" <<'TXT'
# tool:    gcc (Ubuntu 13.3.0-6ubuntu2~24.04.1) 13.3.0
# files:   src/native/sensor_hal.c src/native/test_sensor_hal.c
# ----
src/native/sensor_hal.c: In function 'leak_it':
src/native/sensor_hal.c:38:57: error: leak of 'p' [CWE-401] [-Werror=analyzer-malloc-leak]
    |   38 | int leak_it(int x) { char *p = malloc(8); if (x) return 1; free(p); return 0; }
src/native/sensor_hal.c:33:5: error: '__builtin_memcpy' writing 6 bytes overflows the destination [-Werror=stringop-overflow=]
cc1: all warnings being treated as errors
# ----
RESULT: FAIL, 2 finding line(s) (exit 1)
TXT
echo '{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"CodeQL"}},"results":[]}]}' > "${A}/codeql/cpp.sarif"
echo '{"version":"15.2.4","scan":{"scanner":{"name":"Semgrep"}},"vulnerabilities":[]}' > "${A}/gitlab-sast/gl-sast-report.json"
MAP=(secret-scan="${A}/secret-scan-report" iac-scan="${A}/iac-scan-report" vuln-scan="${A}/vuln-scan-report"
     lint-scan="${A}/lint-scan-report" licence-scan="${A}/licence-scan-report" image-scan="${A}/image-scan-report"
     native-scan="${N}" dast-reports="${A}/dast-reports" sonarqube="${A}/sonarqube" codeql="${A}/codeql" gitlab-sast="${A}/gitlab-sast")
export DEFECTDOJO_URL="http://127.0.0.1:${PORT}" DEFECTDOJO_API_KEY="dd_test_KEY123"
export CI_TOOL=GitHub BRANCH=main RUN_ID=77 TARGET_RELEASE_TAG=v9.9.9 GIT_COMMIT_FULL=abcabcabcabcabcabcabcabcabcabcabcabcabca
run() { (cd "${R}" && "${S}/traceability/defectdojo-push.sh" "$@") > "${WORK}/out.txt" 2>&1; }
calls() { python3 -I -c "import json,sys; c=json.load(open('${WORK}/calls.json')); print(eval(sys.argv[1]))" "$1"; }

# 1. Every present report pushed once, to the right parser and test title.
run "${MAP[@]}" || { cat "${WORK}/out.txt"; fail "push should pass"; }
[ "$(calls 'len(c)')" = 15 ] || { cat "${WORK}/out.txt"; fail "expected 15 uploads, got $(calls 'len(c)')"; }
EXPECT="Gitleaks Scan|gitleaks (git history)
Trivy Scan|Trivy IaC (config)
Trivy Scan|Trivy dependencies (NuGet lock files)
Trivy Scan|Trivy dependencies (C libraries)
Hadolint Dockerfile check|hadolint (Dockerfiles)
ShellCheck Scan|ShellCheck (ci and infra scripts)
ZAP Scan|ZAP baseline (SIL ingress)
SonarQube Scan|SonarQube (open issues + hotspots)
Cppcheck Scan|cppcheck (src/native)
SARIF|clang-tidy (src/native)
SARIF|gcc -fanalyzer (src/native)
GitLab SAST Report|GitLab SAST (Semgrep)
CodeQL Scan|CodeQL cpp
Trivy Scan|Trivy image linux/amd64
Trivy Scan|Trivy image linux/arm64"
[ "$(calls '"\n".join(x["scan_type"]+"|"+x["test_title"] for x in c)')" = "${EXPECT}" ] || fail "parser/test mapping"
[ "$(calls 'any("candidate" in x["file_name"] or "gate" in x["file_name"] for x in c)')" = False ] || fail "candidate or gate file pushed"
pass "15 reports -> 15 tests: right parser and title; pushed digest per platform only (no candidate, no gate file)"

# 2. Run metadata and reimport settings on every push.
[ "$(calls 'all(x["engagement_name"]=="CI GitHub main" and x["product_name"]=="mission-control" and x["product_type_name"]=="MissionControl" and x["version"]=="v9.9.9" and x["build_id"]=="77" and x["branch_tag"]=="main" and x["commit_hash"].startswith("abcabcabcabc") and x["auto_create_context"]=="true" and x["close_old_findings"]=="true" and x["verified"]=="false" for x in c)')" = True ] || fail "metadata"
pass "engagement 'CI GitHub main', version/build/commit/branch, auto-create, close_old_findings, not verified"

# 3. ShellCheck json1 sent as the plain list DefectDojo reads.
calls '[x["file_body"] for x in c if x["scan_type"]=="ShellCheck Scan"][0]' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); assert isinstance(d,list) and d[0]["code"]==2086' || fail "shellcheck conversion"
pass "ShellCheck json1 {comments:[...]} -> list"

# 3b. Image targets sent without tag or digest (else every new build re-opens every CVE).
[ "$(calls '[x["file_body"] for x in c if x["test_title"]=="Trivy image linux/amd64"][0]')" = '{"ArtifactName": "nexus.homelab.local:8082/mc/gw", "Results": [{"Target": "nexus.homelab.local:8082/mc/gw (ubuntu 24.04)"}]}' ] || fail "image target not normalised"
pass "image target: registry port kept, tag and digest stripped"

# 3c. The C reports sent as SARIF: finding lines only (no notes), repository paths, the tool's own
#     level (not the gate's -Werror promotion), CWE as the rule tag DefectDojo reads.
calls '__import__("json").dumps({x["test_title"]: __import__("json").loads(x["file_body"]) for x in c if x["test_title"].endswith("(src/native)")})' > "${WORK}/native.json"
python3 -I - "${WORK}/native.json" <<'PY' || fail "C report -> SARIF conversion"
import json, sys
d = json.load(open(sys.argv[1]))
def got(title):
    run = d[title]["runs"][0]
    tags = {r["id"]: r["properties"]["tags"] for r in run["tool"]["driver"]["rules"]}
    return [(r["ruleId"], r["level"], r["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
             r["locations"][0]["physicalLocation"]["region"]["startLine"], tags[r["ruleId"]]) for r in run["results"]]
assert d["cppcheck (src/native)"]["version"] == "2.1.0"
assert got("cppcheck (src/native)") == [
    ("memleak", "error", "src/native/sensor_hal.c", 38, ["external/cwe/cwe-401"]),
    ("unusedAllocatedMemory", "note", "src/native/sensor_hal.c", 38, ["external/cwe/cwe-563"])], got("cppcheck (src/native)")
assert got("clang-tidy (src/native)") == [
    ("clang-analyzer-security.insecureAPI.strcpy", "warning", "src/native/sensor_hal.c", 33, ["external/cwe/cwe-119"])], got("clang-tidy (src/native)")
assert got("gcc -fanalyzer (src/native)") == [
    ("-Wanalyzer-malloc-leak", "warning", "src/native/sensor_hal.c", 38, ["external/cwe/cwe-401"]),
    ("-Wstringop-overflow", "warning", "src/native/sensor_hal.c", 33, [])], got("gcc -fanalyzer (src/native)")
assert d["gcc -fanalyzer (src/native)"]["runs"][0]["tool"]["driver"]["version"].startswith("gcc (Ubuntu 13")
PY
[ "$(calls '[x["file_body"] for x in c if x["test_title"]=="CodeQL cpp"][0]')" = "$(cat "${A}/codeql/cpp.sarif")" ] || fail "CodeQL SARIF changed"
pass "C reports -> SARIF: findings only, repo paths, tool's own level, CWE tags; CodeQL SARIF sent as is"

# 4. Summary file and log: stats, missing licence report, link; key never written.
grep -q "test 101: 1 active (new test)" "${WORK}/out.txt" || fail "new-test stats line"
grep -q "test 102: 2 active (new 1, closed 2" "${WORK}/out.txt" || fail "delta stats line"
grep -q "licence-scan/licence-findings.json" "${R}/defectdojo/defectdojo-push.txt" || fail "missing report not listed"
grep -q "/product/7/finding/open" "${R}/defectdojo/defectdojo-push.txt" || fail "product link"
grep -rq "${DEFECTDOJO_API_KEY}" "${WORK}/out.txt" "${R}/defectdojo/" && fail "API key printed"
pass "summary: per-test stats, missing reports listed, product link; key not in log or summary"

# 4b. Licences: the filtered findings file is pushed, never the full inventory (MCO-70).
#     (The fake server keeps the 14 uploads of run 1.)
mkdir -p "${A}/licence-scan-report"
echo '{"Results":[{"Target":"full"}]}' > "${A}/licence-scan-report/licence-full.json"
echo '{"Results":[{"Target":"filtered"}]}' > "${A}/licence-scan-report/licence-findings.json"
run licence-scan="${A}/licence-scan-report" || fail "licence push should pass"
[ "$(calls '[(x["test_title"], x["file_name"], "filtered" in x["file_body"]) for x in c[15:]]')" = "[('Trivy licences (NuGet)', 'licence-findings.json', True)]" ] || fail "licence report pushed"
rm -r "${A}/licence-scan-report"
pass "licences: only the filtered findings file is pushed"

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
