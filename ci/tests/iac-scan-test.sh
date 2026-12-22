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

if ci/scripts/scan/iac-scan.sh >/dev/null 2>&1; then pass "repo passes with accepted findings"; else fail "repo failed"; fi

if TRIVY_IGNOREFILE=none.yaml ci/scripts/scan/iac-scan.sh >/dev/null 2>&1; then
  fail "builder root finding passed without its ignore entry"
else pass "accepted finding fails again without the ignore entry"; fi

mkdir -p bad && printf 'FROM alpine:3.22\nRUN echo hi\n' > bad/Dockerfile   # no USER: runs as root
if ci/scripts/scan/iac-scan.sh >/dev/null 2>&1; then fail "new root Dockerfile passed"
else pass "new Dockerfile running as root is refused"; fi
for f in iac-full.json iac-full.txt iac-full.html iac-gate.txt; do
  [ -s "iac-scan/${f}" ] || fail "report ${f} missing"
done
if grep -q "DS-0002" iac-scan/iac-full.txt && grep -q "bad/Dockerfile" iac-scan/iac-gate.txt; then pass "reports written; gate report names the failing file"
else fail "report content"; fi
echo "ALL CHECKS PASSED"
