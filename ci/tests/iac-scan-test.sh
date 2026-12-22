#!/usr/bin/env bash
# Local test for ci/scripts/scan/iac-scan.sh on a throwaway copy of the repo.
#   ci/tests/iac-scan-test.sh                          (trivy binary on PATH; set
#        TRIVY_HTML_TEMPLATE to contrib/html.tpl from the Trivy source)
#   IAC_SCAN_RUNNER=docker ci/tests/iac-scan-test.sh   (pinned image instead)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export IAC_SCAN_RUNNER="${IAC_SCAN_RUNNER:-local}"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

# Working-tree copy (tracked + new files), without .git and build output.
( cd "${ROOT}" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "${WORK}" )
cd "${WORK}"

if TRIVY_IGNOREFILE=none.yaml ci/scripts/scan/iac-scan.sh >/dev/null 2>&1; then
  pass "repo passes without any accepted finding"
else fail "repo failed"; fi

mkdir -p bad && printf 'FROM alpine:3.22\nRUN echo hi\n' > bad/Dockerfile   # no USER: runs as root
if ci/scripts/scan/iac-scan.sh >/dev/null 2>&1; then fail "new root Dockerfile passed"
else pass "new Dockerfile running as root is refused"; fi
for f in iac-full.json iac-full.txt iac-full.html iac-gate.txt; do
  [ -s "iac-scan/${f}" ] || fail "report ${f} missing"
done
if grep -q "DS-0002" iac-scan/iac-full.txt && grep -q "bad/Dockerfile" iac-scan/iac-gate.txt; then pass "reports written; gate report names the failing file"
else fail "report content"; fi

printf 'misconfigurations:\n  - id: DS-0002\n    paths: [bad/Dockerfile]\n    statement: test\n' > accept.yaml
if TRIVY_IGNOREFILE=accept.yaml ci/scripts/scan/iac-scan.sh >/dev/null 2>&1; then pass "an accepted finding passes the gate"
else fail "accepted finding still fails"; fi
if grep -q "DS-0002" iac-scan/iac-full.txt; then pass "the full report still shows the accepted finding"
else fail "accepted finding missing from the full report"; fi
echo "ALL CHECKS PASSED"
