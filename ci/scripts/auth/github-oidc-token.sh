#!/usr/bin/env bash
# Print this GitHub Actions job's OIDC ID token for Vault (never echo it into logs).
#   VAULT_ID_TOKEN="$(ci/scripts/auth/github-oidc-token.sh)"
# Needs `permissions: id-token: write` on the job; GitHub then provides the two env vars below.
# Env: ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN (from GitHub),
#      VAULT_AUDIENCE (default https://vault.homelab.local:8200; must match the Vault role)
set -euo pipefail
: "${ACTIONS_ID_TOKEN_REQUEST_URL:?no OIDC: add 'permissions: id-token: write' to this job}"
: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?no OIDC: add 'permissions: id-token: write' to this job}"
AUD="${VAULT_AUDIENCE:-https://vault.homelab.local:8200}"
# Bearer token in a 600 header file, not on the curl command line.
HDR="$(mktemp)"; chmod 600 "$HDR"; trap 'rm -f "$HDR"' EXIT
printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" > "$HDR"
RESP="$(curl -sSf -H @"$HDR" --get --data-urlencode "audience=${AUD}" "$ACTIONS_ID_TOKEN_REQUEST_URL")"
TOKEN="$(printf '%s' "$RESP" | grep -o '"value" *: *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
[ -n "$TOKEN" ] || { echo "GitHub returned no OIDC token" >&2; exit 1; }
printf '%s' "$TOKEN"
