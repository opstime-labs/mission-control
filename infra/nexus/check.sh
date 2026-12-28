#!/usr/bin/env bash
# Checks Nexus over HTTPS from any machine that has this repository (MCO-95). Changes nothing.
#   check.sh                        certificate, web address, image registry, NuGet links
#   check.sh http-clients [since]   on the mini PC: who still tries plain HTTP (default: last 24h)
# Env: NEXUS_HOST (default nexus.homelab.local), NEXUS_PORT (8081), NEXUS_DOCKER_PORT (8082),
#      NEXUS_IP (connect here instead of looking the name up), CA_CERT (default ci/keys/homelab-ca.crt),
#      NUGET_REPOSITORY (default nuget-group), NEXUS_CONTAINER (default nexus)
# Exit: 0 = all passed (http-clients: nobody tried HTTP), 1 = something failed (or somebody did)
set -euo pipefail
HOST="${NEXUS_HOST:-nexus.homelab.local}"; PORT="${NEXUS_PORT:-8081}"; DOCKER_PORT="${NEXUS_DOCKER_PORT:-8082}"
CA_CERT="${CA_CERT:-$(dirname "$0")/../../ci/keys/homelab-ca.crt}"
RC=0
pass() { echo "PASS  $*"; }; fail() { echo "FAIL  $*" >&2; RC=1; }

if [ "${1:-}" = http-clients ]; then
  LOG="$(docker logs --since "${2:-24h}" "${NEXUS_CONTAINER:-nexus}-tls" 2>/dev/null)"
  # Lines: <time> <scheme> port=... client=... "<method> <path> HTTP/x" <status> "<user agent>"
  HTTP="$(awk '$2 == "http"' <<< "$LOG" | sed -E 's/^[^ ]+ http (port=[^ ]+ client=[^ ]+) "([A-Z]+)[^"]*" [0-9]+ (".*")$/\1 \2 \3/' \
    | sort | uniq -c | sort -rn)"
  echo "HTTPS requests since ${2:-24h}: $(awk '$2 == "https"' <<< "$LOG" | wc -l)"
  [ -n "$HTTP" ] || { echo "Nobody tried plain HTTP."; exit 0; }
  echo "Refused, plain HTTP (requests, port, client, method, program):"; echo "$HTTP"; exit 1
fi
[ $# -eq 0 ] || { echo "usage: check.sh [http-clients [since]]" >&2; exit 64; }

RESOLVE=(); CONNECT="$HOST"
if [ -n "${NEXUS_IP:-}" ]; then
  RESOLVE=(--resolve "$HOST:$PORT:$NEXUS_IP" --resolve "$HOST:$DOCKER_PORT:$NEXUS_IP"); CONNECT="$NEXUS_IP"
fi
get() { curl -sS --noproxy "$HOST" --max-time 20 --cacert "$CA_CERT" "${RESOLVE[@]}" "$@"; }

for port in "$PORT" "$DOCKER_PORT"; do
  CERT="$(openssl s_client -connect "$CONNECT:$port" -servername "$HOST" </dev/null 2>/dev/null | openssl x509 2>/dev/null)" || CERT=""
  if [ -z "$CERT" ]; then fail "port $port does not answer with TLS"; continue; fi
  if openssl verify -CAfile "$CA_CERT" -verify_hostname "$HOST" <<< "$CERT" >/dev/null 2>&1; then
    pass "port $port: certificate for $HOST from the homelab CA"
  else fail "port $port: the certificate is not from the homelab CA, or not for $HOST"; fi
  END="$(openssl x509 -noout -enddate <<< "$CERT" | cut -d= -f2)"
  if openssl x509 -noout -checkend $((30*86400)) <<< "$CERT" >/dev/null; then pass "port $port: valid until $END"
  else fail "port $port: expires within 30 days ($END); renew it (docs/nexus-tls.md)"; fi
done

CODE="$(get -o /dev/null -w '%{http_code}' "https://$HOST:$PORT/service/rest/v1/status")" || true
if [ "$CODE" = 200 ]; then pass "https://$HOST:$PORT answers"; else fail "https://$HOST:$PORT answers $CODE"; fi

# A registry client sends its password to the address in this header, so it must be HTTPS.
HEADER="$(get -o /dev/null -D - "https://$HOST:$DOCKER_PORT/v2/" | tr -d '\r' | grep -i '^www-authenticate:')" || HEADER=""
case "$HEADER" in
  *"realm=\"https://$HOST:$DOCKER_PORT/"*) pass "registry sends logins to https://$HOST:$DOCKER_PORT" ;;
  # "Allow anonymous docker pull" is off in Nexus: it answers "BASIC realm=...", with no address in it.
  *": "[Bb][Aa][Ss][Ii][Cc]" "*) pass "registry asks for a login on https://$HOST:$DOCKER_PORT" ;;
  *) fail "registry login address is wrong: ${HEADER:-no answer}" ;;
esac

INDEX="$(get -w '\n%{http_code}' "https://$HOST:$PORT/repository/${NUGET_REPOSITORY:-nuget-group}/index.json")" || true
case "${INDEX##*$'\n'}" in
  200) if grep -q "http://$HOST" <<< "$INDEX"; then
         fail "the NuGet index still links to http://: set the Base URL capability in Nexus to https://$HOST:$PORT"
       else pass "the NuGet index links to https only"; fi ;;
  *) echo "NOTE  NuGet links not checked: ${NUGET_REPOSITORY:-nuget-group} answers ${INDEX##*$'\n'} without a login" ;;
esac

for port in "$PORT" "$DOCKER_PORT"; do   # 400 = nginx refused it; 000 = no HTTP answer at all
  CODE="$(curl -s --noproxy "$HOST" --max-time 10 "${RESOLVE[@]}" -o /dev/null -w '%{http_code}' "http://$HOST:$port/v2/")" || true
  case "$CODE" in 400|000) pass "port $port: plain HTTP is refused" ;; *) fail "port $port: plain HTTP is answered ($CODE)" ;; esac
done
if [ "$RC" -eq 0 ]; then echo "CHECK PASSED"; else echo "CHECK FAILED" >&2; fi
exit "$RC"
