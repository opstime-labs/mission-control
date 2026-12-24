#!/usr/bin/env bash
# Level 3, step 2 proof: only a protected `main` job of THIS project gets a Vault token,
# and that token can sign and nothing else. GitLab is simulated: we mint ID tokens with a
# local RSA key that the throwaway Vault is told to trust (JWT_VALIDATION_PUBKEY_FILE).
# Usage: vault-gitlab-jwt-test.sh --throwaway     (VAULT_ADDR, VAULT_TOKEN=admin, optional VAULT_CACERT, VAULT_CLI)
# NEVER run against the real homelab Vault: it rewrites auth/jwt-gitlab/config.
set -euo pipefail
[ "${1:-}" = "--throwaway" ] || { echo "Refusing: pass --throwaway to confirm this Vault is disposable" >&2; exit 2; }
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"; S="${HERE}/scripts"
ADMIN_TOKEN="${VAULT_TOKEN}"
PROJECT_ID=4242
AUD="https://vault.homelab.local:8200"
ISS="https://gitlab.com"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/gitlab-sim.key" 2>/dev/null
openssl pkey -in "${WORK}/gitlab-sim.key" -pubout -out "${WORK}/gitlab-sim.pub"

echo "--- bootstrap (admin)"
GITLAB_PROJECT_ID=${PROJECT_ID} JWT_VALIDATION_PUBKEY_FILE="${WORK}/gitlab-sim.pub" \
  "${HERE}/../infra/vault/bootstrap.sh" >/dev/null
GITLAB_PROJECT_ID=${PROJECT_ID} JWT_VALIDATION_PUBKEY_FILE="${WORK}/gitlab-sim.pub" \
  "${HERE}/../infra/vault/bootstrap.sh" >/dev/null && pass "bootstrap is idempotent (ran twice)"

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
mint() {  # mint <claims-json> -> signed JWT (RS256), like GitLab's id_tokens
  local h p s
  h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
  p=$(printf '%s' "$1" | b64url)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "${WORK}/gitlab-sim.key" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
NOW=$(date +%s)
claims() {  # claims <project_id> <ref> <ref_protected> <aud> <exp_offset>
  printf '{"iss":"%s","aud":"%s","sub":"project_path:opstime-labs/mission-control:ref_type:branch:ref:%s","project_id":"%s","project_path":"opstime-labs/mission-control","ref":"%s","ref_type":"branch","ref_protected":%s,"iat":%d,"nbf":%d,"exp":%d}' \
    "$ISS" "$4" "$2" "$1" "$2" "$3" "$NOW" "$((NOW-5))" "$((NOW+$5))"
}
login() { VAULT_ID_TOKEN="$1" "${S}/auth/vault-login.sh" 2>/dev/null; }
refused() {  # refused <description> <jwt>
  if login "$2" >/dev/null; then fail "login allowed: $1"; else pass "login refused: $1"; fi
}

echo "--- who can log in"
TOKEN=$(login "$(mint "$(claims ${PROJECT_ID} main '"true"' "$AUD" 300)")") || fail "main job could not log in"
pass "protected main job of project ${PROJECT_ID} gets a token"
# GitLab sends ref_protected as the STRING "true" (lib/gitlab/ci/jwt_base.rb: build.protected.to_s).
# A boolean would not match the string binding: Vault fails closed.
refused "ref_protected as JSON boolean (fails closed)" "$(mint "$(claims ${PROJECT_ID} main true "$AUD" 300)")"
refused "feature branch"                "$(mint "$(claims ${PROJECT_ID} feature-x '"false"' "$AUD" 300)")"
refused "branch named main but unprotected" "$(mint "$(claims ${PROJECT_ID} main '"false"' "$AUD" 300)")"
refused "another project, same path"    "$(mint "$(claims 9999 main '"true"' "$AUD" 300)")"
refused "token meant for another service" "$(mint "$(claims ${PROJECT_ID} main '"true"' "https://nexus.homelab.local" 300)")"
refused "expired token"                 "$(mint "$(claims ${PROJECT_ID} main '"true"' "$AUD" -60)")"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/gitlab-sim.key" 2>/dev/null
refused "token signed by a different key" "$(mint "$(claims ${PROJECT_ID} main '"true"' "$AUD" 300)")"

echo "--- what the CI token can do"
TTL=$(VAULT_TOKEN="${ADMIN_TOKEN}" ${VAULT_CLI:-vault} write -field=ttl auth/token/lookup token="${TOKEN}")
if [ "${TTL}" -le 300 ]; then pass "token lives ${TTL}s (max 5 min)"
else fail "token ttl ${TTL}"; fi
head -c 50000 /dev/urandom > "${WORK}/app.tar.gz"
VAULT_TOKEN="${TOKEN}" "${S}/sign/vault-sign-blob.sh" "${WORK}/app.tar.gz" >/dev/null || fail "CI token cannot sign"; pass "CI token can sign"
VAULT_TOKEN="${ADMIN_TOKEN}" "${S}/sign/vault-export-pubkey.sh" "${WORK}/release-blob.pub" >/dev/null
"${S}/verify/verify-blob.sh" "${WORK}/app.tar.gz" "${WORK}/app.tar.gz.sig" "${WORK}/release-blob.pub" >/dev/null || fail "verify"; pass "signature verifies with exported public key"
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")
code() { curl -sS "${CA_ARGS[@]}" -o /dev/null -w '%{http_code}' -H "X-Vault-Token: ${TOKEN}" "$@"; }
if [ "$(code "${VAULT_ADDR}/v1/transit/keys/release-blob")" = 403 ]; then pass "CI token cannot read the key"
else fail "CI token cannot read the key"; fi
if [ "$(code "${VAULT_ADDR}/v1/auth/token/lookup-self")" = 403 ]; then pass "CI token has no default policy (cannot even look itself up)"
else fail "CI token has no default policy (cannot even look itself up)"; fi
if [ "$(code -X POST "${VAULT_ADDR}/v1/transit/keys/release-blob/rotate")" = 403 ]; then pass "CI token cannot rotate"
else fail "CI token cannot rotate"; fi

echo "--- firmware key (MCO-80)"
head -c 1024 /dev/urandom > "${WORK}/fw.header"
VAULT_TOKEN="${TOKEN}" TRANSIT_KEY=firmware "${S}/sign/vault-sign-blob.sh" "${WORK}/fw.header" >/dev/null || fail "CI token cannot sign firmware"
VAULT_TOKEN="${ADMIN_TOKEN}" TRANSIT_KEY=firmware "${S}/sign/vault-export-pubkey.sh" "${WORK}/firmware.pub" >/dev/null
"${S}/verify/verify-blob.sh" "${WORK}/fw.header" "${WORK}/fw.header.sig" "${WORK}/firmware.pub" >/dev/null || fail "firmware signature"; pass "GitLab token can sign with the firmware key"
if "${S}/verify/verify-blob.sh" "${WORK}/fw.header" "${WORK}/fw.header.sig" "${WORK}/release-blob.pub" >/dev/null 2>&1; then fail "firmware signature verifies with the release-blob key"
else pass "firmware and release-blob are different keys"; fi
if [ "$(code "${VAULT_ADDR}/v1/transit/keys/firmware")" = 403 ]; then pass "CI token cannot read the firmware key"
else fail "CI token can read the firmware key"; fi

echo "--- audit trail"
VAULT_TOKEN="${ADMIN_TOKEN}" ${VAULT_CLI:-vault} audit list | grep "^file/" >/dev/null || fail "no audit device"; pass "file audit device enabled"
echo "ALL CHECKS PASSED"
