#!/usr/bin/env bash
# Exchange the job's OIDC ID token (GitLab or GitHub) for a short-lived, sign-only Vault token.
# Nothing long-lived is stored in the CI tool: the ID token is minted per job and expires with it.
# Usage: VAULT_TOKEN="$(ci/scripts/auth/vault-login.sh)"     (never echo the result)
# Env:   VAULT_ADDR, VAULT_ID_TOKEN (GitLab: `id_tokens:`; GitHub: ci/scripts/auth/github-oidc-token.sh),
#        VAULT_AUTH_PATH (jwt-gitlab default | jwt-github: one JWT mount per issuer),
#        VAULT_CACERT (pinned CA, e.g. ci/keys/homelab-ca.crt), VAULT_ROLE (default mission-control-release)
set -euo pipefail
: "${VAULT_ADDR:?}" "${VAULT_ID_TOKEN:?VAULT_ID_TOKEN missing: add id_tokens to the job}"
ROLE="${VAULT_ROLE:-mission-control-release}"
WORK="$(mktemp -d)"; chmod 700 "${WORK}"; trap 'rm -rf "${WORK}"' EXIT INT TERM
printf '{"role":"%s","jwt":"%s"}' "${ROLE}" "${VAULT_ID_TOKEN}" > "${WORK}/body.json"
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")
HTTP=$(curl -sS "${CA_ARGS[@]}" -o "${WORK}/resp.json" -w '%{http_code}' \
  -H 'Content-Type: application/json' --data @"${WORK}/body.json" \
  "${VAULT_ADDR%/}/v1/auth/${VAULT_AUTH_PATH:-jwt-gitlab}/login")
if [ "${HTTP}" != "200" ]; then
  echo "Vault login refused (HTTP ${HTTP}):" >&2
  grep -o '"errors":\[[^]]*\]' "${WORK}/resp.json" >&2 || true
  exit 1
fi
TOKEN=$(grep -o '"client_token":"[^"]*"' "${WORK}/resp.json" | cut -d'"' -f4)
[ -n "${TOKEN}" ] || { echo "No client_token in Vault response" >&2; exit 1; }
printf '%s' "${TOKEN}"
