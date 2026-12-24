#!/usr/bin/env bash
# Local test for cancel-stale-approvals.sh (MCO-82), with a stub gh. Needs jq.
#   1. dry run (the default) cancels nothing
#   2. only runs older than the limit are force-cancelled; a fresh run and a fresh rerun of an old run stay
#   3. a run approved between the list and the cancel is skipped
#   4. one failed cancel does not stop the others, and the script exits 1
#   5. an empty list passes; a failed list and bad input stop before any cancel
# Not covered: GitHub itself cancelling the run.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; cat "$WORK/out.txt" >&2 || true; exit 1; }
ago() { date -u -d "$1 hours ago" +%Y-%m-%dT%H:%M:%SZ; }

mkdir "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
case "$args" in
  *"/workflows/"*"status=waiting&branch=main"*) [ -z "${LIST_FAILS:-}" ] || exit 1; cat "$WORK/runs.json" ;;
  *"-X POST"*"/force-cancel"*)
    id="${args#*/runs/}"; id="${id%%/*}"
    [ "$id" != "${CANCEL_FAILS:-}" ] || exit 1
    echo "$id" >> "$WORK/cancelled.txt" ;;
  *"/runs/"*"--jq .status") if [[ "$args" == *"/runs/${APPROVED:-none} "* ]]; then echo in_progress; else echo waiting; fi ;;
  *) echo "unexpected gh call: $args" >&2; exit 9 ;;
esac
STUB
chmod +x "$WORK/bin/gh"
export WORK PATH="$WORK/bin:$PATH" GITHUB_REPOSITORY=o/r
unset GITHUB_STEP_SUMMARY

run() { echo '{"id":'"$1"',"run_number":'"$1"',"created_at":"'"$(ago "$2")"'","run_started_at":"'"$(ago "$3")"'"}'; }
# Two pages, as gh --paginate prints them: 1 and 2 are stale, 3 is fresh, 4 is an old run rerun an hour ago
{ echo '{"workflow_runs":['"$(run 3 2 2),$(run 1 25 25)"']}'; echo '{"workflow_runs":['"$(run 4 90 1),$(run 2 90 90)"']}'; } > "$WORK/runs.json"

check() {   # <what> <expected exit code> <expected cancelled ids> [VAR=value ...]
  local what="$1" want_rc="$2" want="$3" rc=0 got; shift 3
  : > "$WORK/cancelled.txt"
  env "$@" "$ROOT/ci/scripts/release/cancel-stale-approvals.sh" > "$WORK/out.txt" 2>&1 || rc=$?
  got="$(paste -sd' ' "$WORK/cancelled.txt")"
  [ "$rc" = "$want_rc" ] || fail "$what: exit $rc, want $want_rc"
  [ "$got" = "$want" ] || fail "$what: cancelled '$got', want '$want'"
  pass "$what"
}
check "dry run is the default"             0 ""
grep -q "Dry run: 2 run(s)" "$WORK/out.txt" || fail "dry run count"
check "only stale runs are cancelled"      0 "1 2" DRY_RUN=false
check "the age limit is used"              0 "2"   DRY_RUN=false MAX_AGE_HOURS=48
check "a run approved meanwhile is left"   0 "2"   DRY_RUN=false APPROVED=1
check "one failure does not stop the rest" 1 "2"   DRY_RUN=false CANCEL_FAILS=1
check "a failed list cancels nothing"      1 ""    DRY_RUN=false LIST_FAILS=1
check "bad age"                            2 ""    DRY_RUN=false MAX_AGE_HOURS=0
check "bad DRY_RUN"                        2 ""    DRY_RUN=yes
echo '{"workflow_runs":[]}' > "$WORK/runs.json"
check "nothing waiting"                    0 ""    DRY_RUN=false
echo "ALL PASSED"
