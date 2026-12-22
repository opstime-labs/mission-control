#!/usr/bin/env bash
# Local test for ci/scripts/scan/secret-scan.sh and .githooks/pre-commit on a throwaway clone.
# Uses a SYNTHETIC, random token (GitHub-PAT shaped, never valid); nothing is pushed.
#   ci/tests/secret-scan-test.sh                         (gitleaks binary on PATH)
#   SECRET_SCAN_RUNNER=docker ci/tests/secret-scan-test.sh   (pinned image instead)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export SECRET_SCAN_RUNNER="${SECRET_SCAN_RUNNER:-local}"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

git clone -q "${ROOT}" "${WORK}/repo"
# Test the working-tree versions of the files under test, even if not committed yet.
mkdir -p "${WORK}/repo/ci/scripts/scan"
cp "${ROOT}/ci/scripts/scan/secret-scan.sh" "${WORK}/repo/ci/scripts/scan/"
cp "${ROOT}/ci/gitleaks-baseline.json" "${ROOT}/ci/tool-images.conf" "${WORK}/repo/ci/"
cp "${ROOT}/.githooks/pre-commit" "${WORK}/repo/.githooks/"
cd "${WORK}/repo"
git config user.email test@example.invalid; git config user.name test
git config core.hooksPath .githooks
git add -A; git commit -q --no-verify -m "MCO-0: test copies of files under test" || true
export REPORT_DIR="${WORK}/report"

if ci/scripts/scan/secret-scan.sh >/dev/null 2>&1; then pass "history with only baselined findings passes"
else fail "baselined history failed"; fi
if GITLEAKS_BASELINE=/dev/null/none ci/scripts/scan/secret-scan.sh >/dev/null 2>&1; then fail "missing baseline accepted"
else pass "missing baseline refused"; fi

FAKE="ghp_$(head -c 400 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 36)"
printf 'token = "%s"\n' "${FAKE}" > leak.txt
git add leak.txt
if git commit -q -m "MCO-0: commit a fake token here" >/dev/null 2>&1; then fail "pre-commit hook let a token through"
else pass "pre-commit hook blocks a staged token"; fi

git commit -q --no-verify -m "MCO-0: bypass the hook with --no-verify"
if ci/scripts/scan/secret-scan.sh >/dev/null 2>&1; then fail "CI scan missed a --no-verify commit"
else pass "CI scan catches a commit that bypassed the hook"; fi
if grep -q "${FAKE}" "${REPORT_DIR}/gitleaks-report.json"; then fail "secret value in report"
else pass "report is redacted"; fi
echo "ALL CHECKS PASSED"
