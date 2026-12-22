#!/usr/bin/env bash
# Proof for the third signer: only a run of OUR Azure pipeline definition, in our org and project,
# building `main` of our repo, gets a Vault token, and that token can sign and nothing else.
# Azure is simulated: we mint ID tokens with a local RSA key that the throwaway Vault is told to
# trust (AZURE_JWT_VALIDATION_PUBKEY_FILE). Claim names match a real token (ci/azure/oidc-claims-probe.yml).
# Usage: vault-azure-jwt-test.sh --throwaway   (VAULT_ADDR, VAULT_TOKEN=admin, optional VAULT_CACERT, VAULT_CLI)
# NEVER run against the real homelab Vault: it rewrites auth/jwt-azure/config.
set -euo pipefail
[ "${1:-}" = "--throwaway" ] || { echo "Refusing: pass --throwaway to confirm this Vault is disposable" >&2; exit 2; }
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"; S="${HERE}/scripts"
ADMIN_TOKEN="${VAULT_TOKEN}"
ORG=11111111-2222-3333-4444-555555555555
PRJ=66666666-7777-8888-9999-000000000000
DEF=2
REPO="opstime-labs/mission-control"
AUD="api://AzureADTokenExchange"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

for k in az gh gl; do
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/${k}.key" 2>/dev/null
  openssl pkey -in "${WORK}/${k}.key" -pubout -out "${WORK}/${k}.pub"
done

echo "--- bootstrap (admin)"
boot() { GITLAB_PROJECT_ID=4242 JWT_VALIDATION_PUBKEY_FILE="${WORK}/gl.pub" \
  GITHUB_REPOSITORY_ID=1409129642 GITHUB_JWT_VALIDATION_PUBKEY_FILE="${WORK}/gh.pub" \
  AZURE_ORG_ID=${ORG} AZURE_PROJECT_ID=${PRJ} AZURE_DEFINITION_ID=${DEF} \
  AZURE_JWT_VALIDATION_PUBKEY_FILE="${WORK}/az.pub" "${HERE}/../infra/vault/bootstrap.sh" >/dev/null; }
boot; boot && pass "bootstrap with Azure signer is idempotent (ran twice)"

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
mint() {  # mint <claims-json> [key] -> RS256 JWT
  local h p s
  h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
  p=$(printf '%s' "$1" | b64url)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "${2:-${WORK}/az.key}" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
NOW=$(date +%s)
# claims <org> <prj> <def> <repo> <ref> <aud> <exp_offset> [iss]
claims() {
  printf '{"iss":"%s","aud":"%s","sub":"p://opstime-labs/Defence/%s","org_id":"%s","prj_id":"%s","def_id":"%s","rpo_id":"%s","rpo_ref":"%s","run_id":"99","iat":%d,"nbf":%d,"exp":%d}' \
    "${8:-https://vstoken.dev.azure.com/$1}" "$6" "$4" "$1" "$2" "$3" "$4" "$5" "$NOW" "$((NOW-5))" "$((NOW+$7))"
}
ok() { claims $ORG $PRJ $DEF $REPO refs/heads/main "$AUD" 300; }
login() { VAULT_AUTH_PATH=jwt-azure VAULT_ID_TOKEN="$1" "${S}/auth/vault-login.sh" 2>/dev/null; }
refused() { if login "$2" >/dev/null; then fail "login allowed: $1"; else pass "login refused: $1"; fi; }

echo "--- who can log in"
TOKEN=$(login "$(mint "$(ok)")") || fail "our pipeline on main could not log in"
pass "our pipeline definition, building main, gets a token"
refused "another pipeline definition (e.g. a copy)" "$(mint "$(claims $ORG $PRJ 3 $REPO refs/heads/main "$AUD" 300)")"
refused "feature branch run"          "$(mint "$(claims $ORG $PRJ $DEF $REPO refs/heads/feature-x "$AUD" 300)")"
refused "pull request ref"            "$(mint "$(claims $ORG $PRJ $DEF $REPO refs/pull/7/merge "$AUD" 300)")"
refused "another project in our org"  "$(mint "$(claims $ORG 00000000-0000-0000-0000-000000000001 $DEF $REPO refs/heads/main "$AUD" 300)")"
refused "another organization"        "$(mint "$(claims 00000000-0000-0000-0000-00000000000f $PRJ $DEF $REPO refs/heads/main "$AUD" 300)")"
refused "our org id under a foreign issuer" "$(mint "$(claims $ORG $PRJ $DEF $REPO refs/heads/main "$AUD" 300 https://evil.example)")"
refused "another repository"          "$(mint "$(claims $ORG $PRJ $DEF someone/fork refs/heads/main "$AUD" 300)")"
refused "token meant for another service" "$(mint "$(claims $ORG $PRJ $DEF $REPO refs/heads/main https://example.org 300)")"
refused "expired token"               "$(mint "$(claims $ORG $PRJ $DEF $REPO refs/heads/main "$AUD" -60)")"
refused "token signed by another key" "$(mint "$(ok)" "${WORK}/gh.key")"
for m in jwt-github jwt-gitlab; do
  if VAULT_AUTH_PATH=$m VAULT_ID_TOKEN="$(mint "$(ok)")" "${S}/auth/vault-login.sh" >/dev/null 2>&1; then
    fail "Azure token accepted at ${m}"; else pass "Azure token refused at ${m}"; fi
done

echo "--- what the CI token can do"
TTL=$(VAULT_TOKEN="${ADMIN_TOKEN}" ${VAULT_CLI:-vault} write -field=ttl auth/token/lookup token="${TOKEN}")
if [ "${TTL}" -le 300 ]; then pass "token lives ${TTL}s (max 5 min)"
else fail "token ttl ${TTL}"; fi
head -c 50000 /dev/urandom > "${WORK}/app.tar.gz"
VAULT_TOKEN="${TOKEN}" "${S}/sign/vault-sign-blob.sh" "${WORK}/app.tar.gz" >/dev/null || fail "CI token cannot sign"; pass "CI token can sign"
VAULT_TOKEN="${ADMIN_TOKEN}" "${S}/sign/vault-export-pubkey.sh" "${WORK}/release-blob.pub" >/dev/null
"${S}/verify/verify-blob.sh" "${WORK}/app.tar.gz" "${WORK}/app.tar.gz.sig" "${WORK}/release-blob.pub" >/dev/null || fail "verify"
pass "signature verifies with the SAME public key GitLab and GitHub signatures use"
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")
code() { curl -sS "${CA_ARGS[@]}" -o /dev/null -w '%{http_code}' -H "X-Vault-Token: ${TOKEN}" "$@"; }
if [ "$(code "${VAULT_ADDR}/v1/transit/keys/release-blob")" = 403 ]; then pass "CI token cannot read the key"
else fail "CI token can read the key"; fi
if [ "$(code -X POST "${VAULT_ADDR}/v1/transit/keys/release-blob/rotate")" = 403 ]; then pass "CI token cannot rotate"
else fail "CI token can rotate"; fi
echo "ALL CHECKS PASSED"
