#!/usr/bin/env bash
# Print this Azure Pipelines job's OIDC ID token for Vault (never echo it into logs).
#   VAULT_ID_TOKEN="$(ci/scripts/auth/azure-oidc-token.sh)"
# The token carries org_id, prj_id, def_id, rpo_id, rpo_ref (see ci/azure/oidc-claims-probe.yml);
# its audience is fixed to api://AzureADTokenExchange.
# Env: SYSTEM_OIDCREQUESTURI (pipeline variable), SYSTEM_ACCESSTOKEN (map $(System.AccessToken) in env:)
set -euo pipefail
: "${SYSTEM_OIDCREQUESTURI:?not running in Azure Pipelines}"
: "${SYSTEM_ACCESSTOKEN:?map System.AccessToken to SYSTEM_ACCESSTOKEN in the step env}"
HDR="$(mktemp)"; chmod 600 "$HDR"; trap 'rm -f "$HDR"' EXIT
printf 'Authorization: Bearer %s\n' "$SYSTEM_ACCESSTOKEN" > "$HDR"   # not on argv
SEP='?'; case "$SYSTEM_OIDCREQUESTURI" in *\?*) SEP='&';; esac
RESP="$(curl -sSf -X POST -H @"$HDR" -H 'Content-Type: application/json' -d '{}' \
  "${SYSTEM_OIDCREQUESTURI}${SEP}api-version=7.1-preview.1")"
TOKEN="$(printf '%s' "$RESP" | grep -o '"oidcToken" *: *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
[ -n "$TOKEN" ] || { echo "Azure DevOps returned no OIDC token" >&2; exit 1; }
printf '%s' "$TOKEN"
