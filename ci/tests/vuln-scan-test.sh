#!/usr/bin/env bash
# Local test for ci/scripts/scan/vuln-scan.sh on a throwaway copy of the repo.
#   ci/tests/vuln-scan-test.sh                           (trivy binary on PATH; set
#        TRIVY_HTML_TEMPLATE to contrib/html.tpl from the Trivy source)
#   VULN_SCAN_RUNNER=docker ci/tests/vuln-scan-test.sh   (pinned image instead)
# Needs network once, for the vulnerability DB.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export VULN_SCAN_RUNNER="${VULN_SCAN_RUNNER:-local}"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

( cd "${ROOT}" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "${WORK}" )
cd "${WORK}"

if ci/scripts/scan/vuln-scan.sh >/dev/null 2>&1; then pass "repo passes"; else fail "repo failed"; fi
for f in {vuln,native}-{full.json,full.txt,full.html,gate.txt}; do
  [ -s "vuln-scan/${f}" ] || fail "report ${f} missing"
done
if grep -q "packages.lock.json" vuln-scan/vuln-full.txt; then pass "all reports written; lock files scanned"
else fail "lock files not in report"; fi

# Known-vulnerable dependency: Newtonsoft.Json 12.0.1 (CVE-2024-21907 aka GHSA-5crp-9r3c-p9vr, HIGH, fixed 13.0.1).
mkdir -p bad
cat > bad/packages.lock.json <<'EOF'
{
  "version": 1,
  "dependencies": {
    "net8.0": {
      "Newtonsoft.Json": { "type": "Direct", "requested": "[12.0.1, )", "resolved": "12.0.1",
                           "contentHash": "x" }
    }
  }
}
EOF
if ci/scripts/scan/vuln-scan.sh >/dev/null 2>&1; then fail "HIGH CVE in a dependency passed"
else pass "HIGH CVE in a dependency fails the gate"; fi
if grep -q "CVE-2024-21907" vuln-scan/vuln-gate.txt; then pass "gate report names the CVE"
else fail "gate report content"; fi

# Accepting it with a statement + expiry (as in .trivyignore.yaml) lets the gate pass.
# Added to the real file, which also accepts the cJSON CVEs.
cp .trivyignore.yaml accept.yaml
cat >> accept.yaml <<'EOF'
  - id: CVE-2024-21907
    expired_at: 2099-01-01
    statement: test-only acceptance
EOF
if TRIVY_IGNOREFILE=accept.yaml ci/scripts/scan/vuln-scan.sh >/dev/null 2>&1; then
  pass "accepted CVE (ignore file) passes the gate"
else fail "accepted CVE still failed"; fi
if grep -q "CVE-2024-21907" vuln-scan/vuln-full.txt; then pass "accepted CVE still shown in full report"
else fail "accepted CVE hidden from full report"; fi
rm -r bad

# --- C libraries (MCO-81) ---
MF=src/native/third_party/dependencies.cdx.json
scan_fails() {   # scan_fails <what> <text the output must contain>
  local out
  if out="$(ci/scripts/scan/vuln-scan.sh 2>&1)"; then fail "$1: passed"; fi
  if [[ "${out}" == *"$2"* ]]; then pass "$1"; else fail "$1: wrong reason"; fi
}
if grep -q CVE-2026-67216 vuln-scan/native-full.txt; then pass "C library: accepted CVEs still shown in the full report"
else fail "native-full.txt has no cJSON CVE"; fi

cp .trivyignore.yaml keep.yaml
echo 'vulnerabilities: []' > .trivyignore.yaml
scan_fails "cJSON without the accepted CVEs fails the gate" "CVE-2026-67216"
sed 's/expired_at: .*/expired_at: 2020-01-01/' keep.yaml > .trivyignore.yaml
scan_fails "expired acceptances fail the gate" "CVE-2026-67216"
sed '/ vex: /d' keep.yaml > .trivyignore.yaml
scan_fails "accepted cJSON CVE without a VEX justification fails" "'vex' must be one of"
cp keep.yaml .trivyignore.yaml

# An older cJSON: the acceptances are for 1.7.19 only, and CVE-2025-57052 comes back.
cp -R src/native/third_party keep.third_party
sed -i 's/1\.7\.19/1.7.18/g' "${MF}"
sed -i 's/\(CJSON_VERSION_PATCH\) 19/\1 18/' src/native/third_party/cjson/cJSON.h
sed -i "s/\(sha256:cJSON.h\", \"value\": \"\)[0-9a-f]*/\1$(sha256sum src/native/third_party/cjson/cJSON.h | cut -d' ' -f1)/" "${MF}"
scan_fails "older cJSON 1.7.18 fails the gate" "CVE-2025-57052"
rm -r src/native/third_party; cp -R keep.third_party src/native/third_party

sed -i 's/debian-14:cjson/debian-14:no-such-package/' "${MF}"
scan_fails "library without advisory data fails instead of passing blind" "no advisory data for cJSON"
rm -r src/native/third_party; cp -R keep.third_party src/native/third_party

echo '/* x */' >> src/native/third_party/cjson/cJSON.c
scan_fails "changed third-party source fails" "cJSON.c was changed"
rm -r src/native/third_party; cp -R keep.third_party src/native/third_party
echo '/* x */' > src/native/third_party/cjson/cJSON_Utils.c
scan_fails "unlisted third-party file fails" "cJSON_Utils.c: third-party file that is not in the manifest"
rm src/native/third_party/cjson/cJSON_Utils.c
if ci/scripts/scan/vuln-scan.sh >/dev/null 2>&1; then pass "restored repo passes again"; else fail "restored repo failed"; fi
echo "ALL CHECKS PASSED"
