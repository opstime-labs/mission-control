#!/usr/bin/env bash
# Local test for the lint part of .githooks/pre-commit (MCO-68) on a throwaway clone; nothing is pushed.
#   ci/tests/pre-commit-lint-test.sh                     (pinned images: needs docker)
#   PRE_COMMIT_RUNNER=local ci/tests/pre-commit-lint-test.sh   (gitleaks, shellcheck, hadolint on PATH)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export PRE_COMMIT_RUNNER="${PRE_COMMIT_RUNNER:-docker}"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

git clone -q "${ROOT}" "${WORK}/repo"
cp "${ROOT}/.githooks/pre-commit" "${WORK}/repo/.githooks/"   # the working-tree version under test
cd "${WORK}/repo"
git config user.email test@example.invalid; git config user.name test
git config core.hooksPath .githooks
git add -A; git commit -q --no-verify -m "MCO-0: test copy of the hook" || true
commit() { git commit -q -m "MCO-0: $1 test commit" > "${WORK}/out.txt" 2>&1; }

mkdir -p t
# shellcheck disable=SC2016  # writes a script: the variables belong to that script, not to this one
printf '#!/usr/bin/env bash\nset -euo pipefail\nname="${1:-x}"\necho "hello ${name}"\n' > t/good.sh
git add t/good.sh
commit "clean script" || { cat "${WORK}/out.txt"; fail "clean script blocked"; }
pass "clean shell script: commit goes through"

printf '#!/usr/bin/env bash\ncd /tmp\necho done\n' > t/bad.sh   # SC2164 (warning): cd without || exit
git add t/bad.sh
commit "bad script" && fail "SC2164 got through"
grep -q "SC2164" "${WORK}/out.txt" || fail "SC2164 not shown"
grep -q "ShellCheck FINDINGS" "${WORK}/out.txt" || fail "no reject message"
git reset -q t/bad.sh; rm t/bad.sh
pass "cd without || exit (SC2164, warning): commit rejected, finding shown"

# shellcheck disable=SC2016  # writes a script: the variables belong to that script, not to this one
printf '#!/usr/bin/env bash\nx=`date`\necho "$x" $1\n' > t/style.sh   # SC2006 (style) + SC2086 (info): below the gate
git add t/style.sh
commit "style only" || { cat "${WORK}/out.txt"; fail "style-level finding blocked (CI gate is warning)"; }
pass "style and info findings (SC2006, SC2086): not blocked, same threshold as the CI gate"

printf 'FROM ubuntu:latest\nRUN echo hi\n' > t/Dockerfile   # DL3007 (warning): latest tag
git add t/Dockerfile
commit "bad dockerfile" && fail "DL3007 got through"
grep -q "DL3007" "${WORK}/out.txt" || fail "DL3007 not shown"
grep -q "hadolint FINDINGS" "${WORK}/out.txt" || fail "no reject message"
pass "Dockerfile FROM :latest (DL3007, warning): commit rejected, finding shown"

printf 'FROM ubuntu:24.04\nRUN apt-get update && apt-get install -y --no-install-recommends curl \\\n && rm -rf /var/lib/apt/lists/*\n' > t/Dockerfile
git add t/Dockerfile
commit "accepted rule" || { cat "${WORK}/out.txt"; fail "DL3008 blocked although accepted in .hadolint.yaml"; }
pass "unpinned apt package (DL3008): not blocked, accepted in .hadolint.yaml like in CI"

printf '#!/usr/bin/env bash\necho "v2"\n' > t/good.sh; git add t/good.sh
printf '#!/usr/bin/env bash\ncd /tmp\necho done\n' > t/good.sh   # bad edit left UNSTAGED
commit "partly staged" || { cat "${WORK}/out.txt"; fail "unstaged bad edit blocked the staged good version"; }
git checkout -q t/good.sh
pass "checks what is staged: an unstaged bad edit does not block, the staged good version is committed"

echo "notes" > t/notes.md; git add t/notes.md
start=$SECONDS; commit "docs only" || fail "docs-only commit blocked"
grep -q -i "shellcheck\|hadolint" "${WORK}/out.txt" && fail "linters ran with no script or Dockerfile staged"
pass "nothing to lint staged: linters not run ($(( SECONDS - start ))s)"
echo "ALL CHECKS PASSED"
