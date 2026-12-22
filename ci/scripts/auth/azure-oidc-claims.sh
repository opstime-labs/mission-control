#!/usr/bin/env bash
# One-off probe: what does an Azure Pipelines OIDC token actually contain?
# Prints the decoded HEADER and CLAIMS only. The token itself is never printed or written to disk.
# Env (from the pipeline): SYSTEM_OIDCREQUESTURI, SYSTEM_ACCESSTOKEN (mapped explicitly in YAML)
#   SERVICE_CONNECTION_ID  optional: also request a token scoped to that service connection
set -euo pipefail
: "${SYSTEM_OIDCREQUESTURI:?not running in Azure Pipelines (System.OidcRequestUri missing)}"
: "${SYSTEM_ACCESSTOKEN:?map System.AccessToken to SYSTEM_ACCESSTOKEN in the step env}"
HDR="$(mktemp)"; chmod 600 "$HDR"; trap 'rm -f "$HDR"' EXIT
printf 'Authorization: Bearer %s\n' "$SYSTEM_ACCESSTOKEN" > "$HDR"   # not on argv

b64url_decode() { local s="${1//-/+}"; s="${s//_//}"; case $(( ${#s} % 4 )) in 2) s="$s==";; 3) s="$s=";; esac; printf '%s' "$s" | base64 -d; }
probe() {  # probe <label> <url>
  local resp tok
  echo "===== $1 ====="
  resp="$(curl -sS -f -X POST -H @"$HDR" -H 'Content-Type: application/json' -d '{}' "$2")" \
    || { echo "request failed"; return 0; }
  tok="$(printf '%s' "$resp" | grep -o '"oidcToken" *: *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
  [ -n "$tok" ] || { echo "no oidcToken in response"; return 0; }
  echo "--- header"; b64url_decode "$(printf '%s' "$tok" | cut -d. -f1)" | python3 -m json.tool
  echo "--- claims"; b64url_decode "$(printf '%s' "$tok" | cut -d. -f2)" | python3 -m json.tool
  unset tok resp
}
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
case "${SERVICE_CONNECTION_ID:-}" in '$('*) SERVICE_CONNECTION_ID="";; esac   # ADO leaves undefined $(VAR) literal
SEP='?'; case "$SYSTEM_OIDCREQUESTURI" in *\?*) SEP='&';; esac
probe "no service connection" "${SYSTEM_OIDCREQUESTURI}${SEP}api-version=7.1-preview.1"
if [ -n "${SERVICE_CONNECTION_ID:-}" ]; then
  probe "service connection ${SERVICE_CONNECTION_ID}" "${SYSTEM_OIDCREQUESTURI}${SEP}api-version=7.1-preview.1&serviceConnectionId=${SERVICE_CONNECTION_ID}"
fi
echo "===== can Vault fetch the issuer's signing keys? (needs OIDC discovery) ====="
echo "Check the 'iss' above, then on the Vault host: curl -sf <iss>/.well-known/openid-configuration"
