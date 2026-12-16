# shellcheck shell=bash
# Source me: jira_comment "<plain text>"  -> POST a comment on $JIRA_ISSUE. Never fails the job.
# Env: JIRA_API_URL JIRA_ISSUE JIRA_USER JIRA_TOKEN (skips with a warning if any is missing).
jira_comment() {
  if [ -z "${JIRA_API_URL:-}" ] || [ -z "${JIRA_ISSUE:-}" ] || [ -z "${JIRA_USER:-}" ] || [ -z "${JIRA_TOKEN:-}" ]; then
    echo "[WARNING] Jira not configured; comment skipped." >&2; return 0
  fi
  local conf body http
  conf="$(mktemp)"; chmod 600 "$conf"
  # Basic auth header in a 600 config file, never on the curl command line.
  printf 'header = "Authorization: Basic %s"\n' "$(printf '%s:%s' "$JIRA_USER" "$JIRA_TOKEN" | base64 | tr -d '\n')" > "$conf"
  # JSON-escape: backslash, quote, and newlines (multi-line comments become \n).
  body="$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk 'NR>1{printf "\\n"} {printf "%s", $0}')"
  http="$(curl -s -o /dev/null -w '%{http_code}' -X POST -K "$conf" \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d "{\"body\": \"${body}\"}" "${JIRA_API_URL}/${JIRA_ISSUE}/comment" || true)"
  rm -f "$conf"
  [ "$http" = "201" ] || echo "[WARNING] Jira comment on ${JIRA_ISSUE} failed: HTTP ${http}" >&2
}
