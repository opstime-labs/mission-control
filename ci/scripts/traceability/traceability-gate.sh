#!/usr/bin/env bash
# Traceability gate: every commit in the push must start with "<KEY>-<n>: " and
# every referenced Jira issue must EXIST (HTTP 200). Fails closed.
#
# Env (GitLab predefined): CI_COMMIT_SHA, CI_COMMIT_BEFORE_SHA,
#   CI_MERGE_REQUEST_DIFF_BASE_SHA (MR pipelines)
# Env (CI variables): JIRA_API_URL (.../rest/api/2/issue), JIRA_USER, JIRA_TOKEN
# Optional: TRACEABILITY_SKIP_JIRA_LOOKUP=true  (format check only; for offline tests)
# Output: prints JIRA_KEY=<key of the newest commit> on the last line of stdout
set -euo pipefail

KEY_RE='^([A-Z][A-Z0-9]{1,9}-[0-9]+):[[:space:]]+[^[:space:]]'
ZERO=0000000000000000000000000000000000000000
HEAD_SHA="${CI_COMMIT_SHA:-$(git rev-parse HEAD)}"

# 1. Work out which commits this pipeline introduces
BASE="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-${CI_COMMIT_BEFORE_SHA:-}}"
if [ -n "${BASE}" ] && [ "${BASE}" != "${ZERO}" ] && git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
  RANGE="${BASE}..${HEAD_SHA}"
else
  echo "[traceability] No usable base commit (new branch, force-push or shallow clone): checking HEAD only." >&2
  RANGE="-1 ${HEAD_SHA}"
fi
# shellcheck disable=SC2086
mapfile -t SHAS < <(git rev-list --no-merges ${RANGE})
[ "${#SHAS[@]}" -gt 0 ] || { echo "[traceability] No non-merge commits in range; nothing to check." >&2; SHAS=("${HEAD_SHA}"); }

# 2. Format check on every commit subject
declare -A KEYS=()
FAILED=0
NEWEST_KEY=""
for sha in "${SHAS[@]}"; do
  subject=$(git log -1 --format=%s "${sha}")
  if [[ "${subject}" =~ ${KEY_RE} ]]; then
    key="${BASH_REMATCH[1]}"
    KEYS["${key}"]=1
    [ -n "${NEWEST_KEY}" ] || NEWEST_KEY="${key}"
    echo "[traceability] OK   ${sha:0:8} ${key}"
  else
    echo "[traceability] FAIL ${sha:0:8} no Jira key: \"${subject}\"" >&2
    FAILED=1
  fi
done
[ "${FAILED}" -eq 0 ] || { echo "TRACEABILITY GATE FAILED: every commit subject must start with '<KEY>-<n>: '" >&2; exit 1; }

# 3. Existence check: a well-formed key is not proof the ticket exists
if [ "${TRACEABILITY_SKIP_JIRA_LOOKUP:-false}" = "true" ]; then
  echo "[traceability] Jira lookup skipped (TRACEABILITY_SKIP_JIRA_LOOKUP=true)" >&2
else
  : "${JIRA_API_URL:?missing}" "${JIRA_USER:?missing}" "${JIRA_TOKEN:?missing}"
  CONF=$(mktemp); chmod 600 "${CONF}"
  trap 'rm -f "${CONF}"' EXIT INT TERM
  printf 'user = "%s:%s"\n' "${JIRA_USER}" "${JIRA_TOKEN}" > "${CONF}"
  for key in "${!KEYS[@]}"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' -K "${CONF}" --max-time 15 "${JIRA_API_URL}/${key}?fields=key" || true)
    case "${code}" in
      200) echo "[traceability] Jira issue ${key} exists" ;;
      404) echo "TRACEABILITY GATE FAILED: Jira issue ${key} does not exist (HTTP 404)" >&2; FAILED=1 ;;
      401|403) echo "TRACEABILITY GATE FAILED: Jira auth/permission error for ${key} (HTTP ${code}); check JIRA_USER/JIRA_TOKEN" >&2; FAILED=1 ;;
      *) echo "TRACEABILITY GATE FAILED: Jira unreachable for ${key} (HTTP ${code}); failing closed" >&2; FAILED=1 ;;
    esac
  done
  [ "${FAILED}" -eq 0 ] || exit 1
fi

echo "JIRA_KEY=${NEWEST_KEY}"
