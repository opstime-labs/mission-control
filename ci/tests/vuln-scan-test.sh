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
for f in vuln-full.json vuln-full.txt vuln-full.html vuln-gate.txt; do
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
cat > accept.yaml <<'EOF'
vulnerabilities:
  - id: CVE-2024-21907
    expired_at: 2099-01-01
    statement: test-only acceptance
EOF
if TRIVY_IGNOREFILE=accept.yaml ci/scripts/scan/vuln-scan.sh >/dev/null 2>&1; then
  pass "accepted CVE (ignore file) passes the gate"
else fail "accepted CVE still failed"; fi
if grep -q "CVE-2024-21907" vuln-scan/vuln-full.txt; then pass "accepted CVE still shown in full report"
else fail "accepted CVE hidden from full report"; fi
echo "ALL CHECKS PASSED"
