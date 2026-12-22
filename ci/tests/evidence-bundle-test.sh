#!/usr/bin/env bash
# Local test for the release evidence bundle (MCO-65). Needs openssl, python3, curl.
# A throwaway Ed25519 key stands in for Vault's release-blob key (same raw-signature format), and a
# tiny Python HTTP server stands in for the Nexus raw feed (GET the raw release files, PUT uploads).
#   1. evidence.json carries the full 40-char SHA and the image digest
#   2. the bundle holds the reports (mapped names too), the raw release files from "Nexus",
#      evidence.json, MANIFEST.txt (gaps listed) and SHA256SUMS; it is uploaded next to the raw release
#   3. index.html shows the run, gates and reports, escapes hostile file names, loads nothing
#   4. same inputs -> same zip hash (reproducible)
#   5. a signed bundle verifies; tampering is refused: zip byte flipped, a file swapped with a
#      re-hashed manifest, an extra unlisted file, a path that escapes the folder
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S="${ROOT}/ci/scripts"
WORK="$(mktemp -d)"; SERVER_PID=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; [ -n "${KEEP:-}" ] || rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
cd "${WORK}"
git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m "MCO-65: test"
FULL="$(git rev-parse HEAD)"

# --- fake Nexus: serves nexus/<path> on GET, stores PUT bodies under nexus/ --------------------
mkdir -p nexus/sensor-gateway/gitlab-7
REL="mission-control-api-7-abc1234.tar.gz"
for ext in .sha256 .sha256.sig .cdx.json .provenance.json .provenance.json.sig; do
  printf 'raw %s\n' "$ext" > "nexus/sensor-gateway/gitlab-7/${REL}${ext}"
done
openssl genpkey -algorithm ed25519 -out k.pem 2>/dev/null
openssl pkey -in k.pem -pubout -out k.pub
openssl genpkey -algorithm ed25519 -out wrong.pem 2>/dev/null
cat > server.py <<'PY'
import base64, http.server, json, os, subprocess, sys, tempfile
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory="nexus", **k)
    def log_message(self, *a): pass
    def do_PUT(self):
        p = os.path.join("nexus", self.path.lstrip("/"))
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f: f.write(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(201); self.end_headers()
    def do_POST(self):   # fake Vault: JWT login, transit sign with the key named in vault-key.txt
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.startswith("/v1/auth/"):
            out = {"auth": {"client_token": "fake-token"}}
        else:
            with tempfile.NamedTemporaryFile() as m:
                m.write(base64.b64decode(body["input"])); m.flush()
                sig = subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", open("vault-key.txt").read().strip(),
                                      "-rawin", "-in", m.name], check=True, capture_output=True).stdout
            out = {"data": {"signature": "vault:v1:" + base64.b64encode(sig).decode(), "key_version": 1}}
        b = json.dumps(out, separators=(",", ":")).encode()   # compact, like Vault
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_port, flush=True); s.serve_forever()
PY
python3 -I server.py > port.txt & SERVER_PID=$!
for _ in $(seq 50); do [ -s port.txt ] && break; sleep 0.1; done
BASE="http://127.0.0.1:$(cat port.txt)"

# --- inputs: reports as each CI tool leaves them ----------------------------------------------
mkdir -p secret-scan iac-scan sbom TestResults ci-artifacts/vuln-scan-report
echo '{"findings":[]}' > secret-scan/gitleaks-report.json
echo '<html>iac</html>' > iac-scan/iac-full.html
echo 'gate ok' > iac-scan/iac-gate.txt
echo '{}' > 'iac-scan/<img src=x onerror=alert(1)>.json'   # hostile file name: must be escaped in index.html
echo '{"bomFormat":"CycloneDX"}' > sbom/sbom-linux-amd64.cdx.json
echo '<TestRun/>' > TestResults/test_results.trx
echo '{"Results":[]}' > ci-artifacts/vuln-scan-report/vuln-full.json

ZERO_DIGEST="sha256:$(printf '%064d' 1)"
export CI_TOOL=GitLab RUN_ID=7 RUN_URL=https://gitlab.example.invalid/p/-/pipelines/99 BRANCH=main \
       SHORT_SHA=abc1234 TARGET_RELEASE_TAG=7-abc1234 JIRA_ISSUE=MCO-65 \
       IMAGE_REF="nexus.example.invalid/mc@${ZERO_DIGEST}" \
       RAW_ARTIFACT_URL="${BASE}/sensor-gateway/gitlab-7/${REL}" \
       RESULT_BUILD_TEST=success RESULT_RAW=success RESULT_IMAGE=success RESULT_SIGN=success \
       NEXUS_RAW_BASE="${BASE}" NEXUS_USER=ci NEXUS_PASS=not-a-real-secret
"${S}/traceability/release-report.sh" summary > /dev/null 2>&1
python3 -I - "${FULL}" <<'PY' || fail "evidence.json fields"
import json, sys
e = json.load(open("release-report/evidence.json"))
assert e["commit_full"] == sys.argv[1] and len(e["commit_full"]) == 40, e["commit_full"]
assert e["image_digest"] == "sha256:" + "0" * 63 + "1", e["image_digest"]
PY
pass "evidence.json has the full SHA and the image digest"

ARGS=(secret-scan iac-scan vuln-scan=ci-artifacts/vuln-scan-report lint-scan TestResults sbom dast-reports)
"${S}/traceability/evidence-bundle.sh" "${ARGS[@]}" > /dev/null 2>&1 || fail "bundle build (default)"
[ ! -e release-report/evidence ] && [ -s release-report/evidence-summary.md ] || fail "unzipped copy made without EVIDENCE_VIEW_COPY"
pass "default: no unzipped copy (only GitLab asks for one), summary still written"
EVIDENCE_VIEW_COPY=true "${S}/traceability/evidence-bundle.sh" "${ARGS[@]}" > bundle.log 2>&1 || { cat bundle.log; fail "bundle build"; }
ZIP="release-report/mission-control-evidence-7-abc1234.zip"
[ -s "$ZIP" ] && [ -s "$ZIP.sha256" ] || fail "zip or checksum missing"
python3 -I - "$ZIP" "$REL" <<'PY' || fail "bundle content"
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); n = set(z.namelist()); rel = sys.argv[2]
for want in ["evidence/evidence.json", "evidence/summary.txt", "evidence/MANIFEST.txt", "evidence/SHA256SUMS",
             "evidence/reports/secret-scan/gitleaks-report.json", "evidence/reports/vuln-scan/vuln-full.json",
             "evidence/reports/sbom/sbom-linux-amd64.cdx.json", "evidence/reports/TestResults/test_results.trx",
             f"evidence/raw-release/{rel}.provenance.json.sig", f"evidence/raw-release/{rel}.cdx.json"]:
    assert want in n, want
m = z.read("evidence/MANIFEST.txt").decode()
assert "reports/lint-scan: not present" in m and "reports/dast-reports: not present" in m, m
assert "Signature: NONE" in m, m
PY
pass "bundle holds reports (mapped vuln-scan too), raw release files, evidence.json; gaps listed in MANIFEST"
python3 -I - "$ZIP" "${FULL}" <<'PY' || fail "index.html"
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); page = z.read("evidence/index.html").decode()
assert "  index.html\n" in z.read("evidence/SHA256SUMS").decode(), "index.html not in SHA256SUMS"
assert sys.argv[2] in page and "MCO-65" in page, "run details"
assert "Content-Security-Policy" in page and "default-src 'none'" in page, "CSP"
assert "<script" not in page.lower() and "<img" not in page.lower(), "unescaped markup"
assert "&lt;img src=x onerror=alert(1)&gt;.json" in page, "hostile name not shown escaped"
assert 'href="reports/secret-scan/gitleaks-report.json"' in page, "report link"
assert 'href="reports/iac-scan/iac-gate.txt"' in page, "gate file link"
assert '<td>lint-scan</td><td class="none">missing</td>' in page, "missing report row"
assert '<td class="pass">PASSED</td>' in page and '<td class="none">NOT RUN</td>' in page, "gate colours"
PY
pass "index.html: run details, gates, report and gate-file links, missing rows, hostile file name escaped, CSP"
[ -s release-report/evidence/index.html ] && [ -s release-report/evidence/reports/secret-scan/gitleaks-report.json ] \
  || fail "unzipped viewing copy missing"
S_MD=release-report/evidence-summary.md
if ! { grep -q '^| Build, unit tests, SonarQube SAST | PASSED |$' "$S_MD" && grep -q '^| lint-scan | missing: ' "$S_MD" \
  && grep -q "^Bundle in Nexus: ${BASE}/sensor-gateway/gitlab-7/" "$S_MD" && ! grep -q '<' "$S_MD"; }; then
  cat "$S_MD"; fail "evidence-summary.md"
fi
python3 -I - "${S}/lib/evidence_index.py" <<'PY' || fail "Markdown escaping"
import runpy, sys
md = runpy.run_path(sys.argv[1])["md"]
assert md("a|b") == "a\\|b" and md("<img src=x>") == "&lt;img src=x&gt;" and md("x`y\nz") == "x'y z", md("a|b")
PY
pass "viewing copies: evidence/ unzipped for the artifact browser, evidence-summary.md for run pages (escaped)"
for f in "$(basename "$ZIP")" "$(basename "$ZIP").sha256"; do
  cmp -s "release-report/$f" "nexus/sensor-gateway/gitlab-7/$f" || fail "upload of $f"
done
grep -q "^EVIDENCE_BUNDLE_URL=${BASE}/sensor-gateway/gitlab-7/" release-report/bundle.env || fail "bundle.env"
pass "zip + checksum uploaded to the raw release folder in Nexus"

cp "$ZIP" first.zip
"${S}/traceability/evidence-bundle.sh" "${ARGS[@]}" > /dev/null 2>&1
cmp -s first.zip "$ZIP" || fail "same inputs gave a different zip"
pass "reproducible: same inputs, same zip hash"

# --- signature (throwaway key in place of Vault) and tamper tests ------------------------------
sign() { openssl pkeyutl -sign -inkey k.pem -rawin -in "$1" -out "$1.sig"; }
sign "$ZIP.sha256"
"${S}/verify/verify-evidence-bundle.sh" "$ZIP" "$ZIP.sha256" "$ZIP.sha256.sig" k.pub > /dev/null || fail "signed bundle"
pass "signed bundle verifies (outer signature + inner SHA256SUMS)"

refuse() {  # refuse <label> <verify args...>
  local label="$1"; shift
  if "${S}/verify/verify-evidence-bundle.sh" "$@" > /dev/null 2>&1; then fail "tampered bundle accepted: ${label}"; fi
  pass "refused: ${label}"
}
NAME="$(basename "$ZIP")"
mkdir t && cp "$ZIP" "t/$NAME"
printf '\x00' | dd of="t/$NAME" bs=1 seek=100 count=1 conv=notrunc 2>/dev/null
refuse "one byte of the zip changed" "t/$NAME" "$ZIP.sha256" "$ZIP.sha256.sig" k.pub

rezip() {  # rezip <out.zip> <python edit>: copy the bundle, apply an edit to the entry dict
  python3 -I - "$ZIP" "$1" "$2" <<'PY'
import sys, zipfile
src, out, edit = sys.argv[1:4]
e = {i.filename: zipfile.ZipFile(src).read(i.filename) for i in zipfile.ZipFile(src).infolist()}
exec(edit)
with zipfile.ZipFile(out, "w") as z:
    for k, v in e.items(): z.writestr(k, v)
PY
  ( cd "$(dirname "$1")" && sha256sum "$(basename "$1")" > "$(basename "$1").sha256" )
}
mkdir t2 t3 t4
rezip "t2/$NAME" 'e["evidence/reports/secret-scan/gitleaks-report.json"] = b"{}\n"'
refuse "report swapped, zip re-hashed, old signature" "t2/$NAME" "t2/$NAME.sha256" "$ZIP.sha256.sig" k.pub
refuse "report swapped (checksum-only mode)" --unsigned "t2/$NAME" "t2/$NAME.sha256"
rezip "t3/$NAME" 'e["evidence/reports/extra.txt"] = b"added later\n"'
refuse "file not listed in SHA256SUMS" --unsigned "t3/$NAME" "t3/$NAME.sha256"
rezip "t4/$NAME" 'e["evidence/../../escape.txt"] = b"x\n"'
refuse "path escapes the bundle folder" --unsigned "t4/$NAME" "t4/$NAME.sha256"

# --- the CI path: SIGN_WITH_VAULT=true signs through (fake) Vault, self-checks, uploads the .sig --
echo k.pem > vault-key.txt
rm -f "nexus/sensor-gateway/gitlab-7/${NAME}.sha256.sig"
SIGN_WITH_VAULT=true VAULT_ADDR="${BASE}" VAULT_ID_TOKEN=fake RELEASE_BLOB_PUBLIC_KEY=k.pub \
  "${S}/traceability/evidence-bundle.sh" "${ARGS[@]}" > sign.log 2>&1 || { cat sign.log; fail "Vault-signed bundle"; }
grep -q "^Signature: Ed25519" sign.log || fail "MANIFEST signing line"
"${S}/verify/verify-evidence-bundle.sh" "nexus/sensor-gateway/gitlab-7/${NAME}" "nexus/sensor-gateway/gitlab-7/${NAME}.sha256" \
  "nexus/sensor-gateway/gitlab-7/${NAME}.sha256.sig" k.pub > /dev/null || fail "uploaded bundle does not verify"
pass "SIGN_WITH_VAULT=true: signed in Vault, self-checked, the copy in Nexus verifies"
echo wrong.pem > vault-key.txt
if SIGN_WITH_VAULT=true VAULT_ADDR="${BASE}" VAULT_ID_TOKEN=fake RELEASE_BLOB_PUBLIC_KEY=k.pub \
  "${S}/traceability/evidence-bundle.sh" "${ARGS[@]}" > /dev/null 2>&1; then fail "signature by the wrong key was uploaded"; fi
pass "refused: Vault signed with a key other than the pinned one (job fails before upload)"
echo "ALL EVIDENCE BUNDLE TESTS PASSED"
