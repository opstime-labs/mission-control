#!/usr/bin/env bash
# Cancel GitHub Actions runs of main that have waited too long for the release approval (MCO-82).
# Every push to main ends in a run that waits for a reviewer; GitHub itself gives up after 30 days.
#
# Force-cancel, not cancel, on purpose. release-review has `if: always() && ...`, and GitHub does not
# cancel a job whose condition is still true: after a normal cancel the run keeps waiting, and approving
# it still deploys. Force-cancel ignores the conditions, so the evidence job does not start either: no
# Jira comment, no evidence bundle, and no old scan reports pushed over newer ones in DefectDojo.
#
# Usage: cancel-stale-approvals.sh
# Env:   GH_TOKEN            needs actions: write (read is enough for a dry run)
#        GITHUB_REPOSITORY   owner/repo
#        MAX_AGE_HOURS       default 24, counted from the start of the run's latest attempt
#        DRY_RUN             true (default): only list | false: cancel
#        WORKFLOW_FILE       default mission-control-ci-cd.yml
#        BRANCH              default main
# Needs gh and jq. Exits 1 if a run could not be cancelled, 2 on bad input.
set -euo pipefail
: "${GITHUB_REPOSITORY:?}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-24}"
DRY_RUN="${DRY_RUN:-true}"
WORKFLOW_FILE="${WORKFLOW_FILE:-mission-control-ci-cd.yml}"
BRANCH="${BRANCH:-main}"
[[ "$MAX_AGE_HOURS" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "MAX_AGE_HOURS must be a whole number from 1 to 9999" >&2; exit 2; }
case "$DRY_RUN" in true|false) ;; *) echo "DRY_RUN must be true or false" >&2; exit 2 ;; esac
API="repos/${GITHUB_REPOSITORY}/actions"

# The whole list first: cancelling while paging would shift the pages.
# run_started_at, not created_at: a rerun of an old run is a new request for approval.
RUNS="$(gh api --paginate "${API}/workflows/${WORKFLOW_FILE}/runs?status=waiting&branch=${BRANCH}&per_page=100")"
STALE="$(jq -r --argjson hours "$MAX_AGE_HOURS" '
  .workflow_runs[]
  | select((now - (.run_started_at | fromdateiso8601)) > $hours * 3600)
  | "\(.id) \(.run_number) \(.run_started_at)"' <<< "$RUNS")"

found=0; cancelled=0; skipped=0; failed=0
while read -r id number started; do
  [ -n "$id" ] || continue
  found=$((found + 1))
  if [ "$DRY_RUN" = true ]; then echo "would cancel #${number}, waiting since ${started}"; continue; fi
  # Asked again right before the cancel: a run approved in the meantime is deploying, so leave it alone.
  if ! status="$(gh api "${API}/runs/${id}" --jq .status)"; then
    echo "WARNING: could not read run #${number}" >&2; failed=$((failed + 1)); continue
  fi
  if [ "$status" != waiting ]; then
    echo "skipped #${number}: now ${status}"; skipped=$((skipped + 1)); continue
  fi
  if gh api -X POST "${API}/runs/${id}/force-cancel" --silent; then
    echo "cancelled #${number}, waiting since ${started}"; cancelled=$((cancelled + 1))
  else
    echo "WARNING: could not cancel run #${number}" >&2; failed=$((failed + 1))
  fi
done <<< "$STALE"

if [ "$DRY_RUN" = true ]; then
  RESULT="Dry run: ${found} run(s) waiting for approval for more than ${MAX_AGE_HOURS} h. Nothing cancelled."
else
  RESULT="${found} run(s) waiting for approval for more than ${MAX_AGE_HOURS} h: ${cancelled} cancelled, ${skipped} skipped, ${failed} failed."
fi
echo "$RESULT"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$RESULT" >> "$GITHUB_STEP_SUMMARY"; fi
[ "$failed" -eq 0 ]
