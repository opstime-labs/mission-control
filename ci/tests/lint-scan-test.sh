#!/usr/bin/env bash
# Local test for ci/scripts/scan/lint-scan.sh on a throwaway git copy of the repo.
#   ci/tests/lint-scan-test.sh                           (hadolint + shellcheck on PATH)
#   LINT_SCAN_RUNNER=docker ci/tests/lint-scan-test.sh   (pinned images instead)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export LINT_SCAN_RUNNER="${LINT_SCAN_RUNNER:-local}"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

# Working-tree copy (tracked + new files) in a fresh git repo: lint-scan lints git-tracked files.
( cd "${ROOT}" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "${WORK}" )
cd "${WORK}"
track() { git add -A >/dev/null; }
git init -q . && track

if ci/scripts/scan/lint-scan.sh >/dev/null 2>&1; then pass "repo passes"
else fail "repo failed"; fi
for f in hadolint-full.txt hadolint-full.json shellcheck-full.txt shellcheck-full.json lint-gate.txt; do
  [ -f "lint-scan/${f}" ] || fail "report ${f} missing"
done
if grep -q "DL3008" lint-scan/hadolint-full.txt; then pass "full report shows the accepted DL3008"
else fail "accepted rule hidden from the full report"; fi

# shellcheck disable=SC2016  # writes a script: the variables belong to that script, not to this one
mkdir -p bad && printf '#!/usr/bin/env bash\nset -euo pipefail\nfor f in $(ls *.txt); do echo $f; done\n' > bad/loop.sh
track
if ci/scripts/scan/lint-scan.sh >/dev/null 2>&1; then fail "script with SC2045 passed"; fi
if grep -q "bad/loop.sh.*SC2045" lint-scan/lint-gate.txt \
  && grep -q "RESULT: FAIL" lint-scan/lint-gate.txt; then pass "ShellCheck warning fails the gate and names the file"
else fail "gate report content"; fi
rm -rf bad

mkdir -p bad && printf 'FROM alpine:3.22\nRUN cd /tmp && echo hi\n' > bad/Dockerfile   # DL3003 warning
track
if ci/scripts/scan/lint-scan.sh >/dev/null 2>&1; then fail "Dockerfile with DL3003 passed"; fi
if grep -q "bad/Dockerfile.*DL3003" lint-scan/lint-gate.txt; then pass "hadolint warning fails the gate"
else fail "hadolint gate content"; fi
echo "ALL CHECKS PASSED"
