#!/usr/bin/env bash
# Proof for the second signer: only a push to `main` of THIS repository, running OUR workflow file
# on a self-hosted runner, gets a Vault token, and that token can sign and nothing else.
# GitHub is simulated: we mint ID tokens with a local RSA key that the throwaway Vault is told to
# trust (GITHUB_JWT_VALIDATION_PUBKEY_FILE).
# Usage: vault-github-jwt-test.sh --throwaway   (VAULT_ADDR, VAULT_TOKEN=admin, optional VAULT_CACERT, VAULT_CLI)
# NEVER run against the real homelab Vault: it rewrites auth/jwt-github/config.
set -euo pipefail
[ "${1:-}" = "--throwaway" ] || { echo "Refusing: pass --throwaway to confirm this Vault is disposable" >&2; exit 2; }
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"; S="${HERE}/scripts"
ADMIN_TOKEN="${VAULT_TOKEN}"
REPO_ID=1409129642
REPO="opstime-labs/mission-control"
WF=".github/workflows/mission-control-ci-cd.yml"
AUD="https://vault.homelab.local:8200"
ISS="https://token.actions.githubusercontent.com"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/gh.key" 2>/dev/null
openssl pkey -in "${WORK}/gh.key" -pubout -out "${WORK}/gh.pub"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/gl.key" 2>/dev/null
openssl pkey -in "${WORK}/gl.key" -pubout -out "${WORK}/gl.pub"

echo "--- bootstrap (admin)"
boot() { GITLAB_PROJECT_ID=4242 JWT_VALIDATION_PUBKEY_FILE="${WORK}/gl.pub" GITHUB_REPOSITORY_ID=${REPO_ID} \
  GITHUB_JWT_VALIDATION_PUBKEY_FILE="${WORK}/gh.pub" "${HERE}/../infra/vault/bootstrap.sh" >/dev/null; }
boot; boot && pass "bootstrap with GitHub signer is idempotent (ran twice)"

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
mint() {  # mint <claims-json> [key] -> RS256 JWT
  local h p s
  h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
  p=$(printf '%s' "$1" | b64url)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "${2:-${WORK}/gh.key}" -binary | b64url)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
NOW=$(date +%s)
# claims <repo_id> <ref> <event> <workflow_ref> <runner_env> <aud> <exp_offset> [iss]
claims() {
  printf '{"iss":"%s","aud":"%s","sub":"repo:%s:ref:%s","repository":"%s","repository_id":"%s","ref":"%s","ref_type":"branch","event_name":"%s","job_workflow_ref":"%s","runner_environment":"%s","iat":%d,"nbf":%d,"exp":%d}' \
    "${8:-$ISS}" "$6" "$REPO" "$2" "$REPO" "$1" "$2" "$3" "$4" "$5" "$NOW" "$((NOW-5))" "$((NOW+$7))"
}
GOOD_WF="${REPO}/${WF}@refs/heads/main"
ok() { claims ${REPO_ID} refs/heads/main push "$GOOD_WF" self-hosted "$AUD" 300; }
login() { VAULT_AUTH_PATH=jwt-github VAULT_ID_TOKEN="$1" "${S}/auth/vault-login.sh" 2>/dev/null; }
refused() { if login "$2" >/dev/null; then fail "login allowed: $1"; else pass "login refused: $1"; fi; }

echo "--- who can log in"
TOKEN=$(login "$(mint "$(ok)")") || fail "push to main could not log in"
pass "push to main, our workflow, self-hosted runner gets a token"
refused "pull request ref"            "$(mint "$(claims ${REPO_ID} refs/pull/7/merge pull_request "$GOOD_WF" self-hosted "$AUD" 300)")"
refused "feature branch push"         "$(mint "$(claims ${REPO_ID} refs/heads/feature-x push "$GOOD_WF" self-hosted "$AUD" 300)")"
refused "workflow_dispatch on main"   "$(mint "$(claims ${REPO_ID} refs/heads/main workflow_dispatch "$GOOD_WF" self-hosted "$AUD" 300)")"
refused "another workflow file"       "$(mint "$(claims ${REPO_ID} refs/heads/main push "${REPO}/.github/workflows/evil.yml@refs/heads/main" self-hosted "$AUD" 300)")"
refused "our workflow from a branch"  "$(mint "$(claims ${REPO_ID} refs/heads/main push "${REPO}/${WF}@refs/heads/feature-x" self-hosted "$AUD" 300)")"
refused "GitHub-hosted runner"        "$(mint "$(claims ${REPO_ID} refs/heads/main push "$GOOD_WF" github-hosted "$AUD" 300)")"
refused "another repository id"       "$(mint "$(claims 999 refs/heads/main push "$GOOD_WF" self-hosted "$AUD" 300)")"
refused "token meant for another service" "$(mint "$(claims ${REPO_ID} refs/heads/main push "$GOOD_WF" self-hosted https://example.org 300)")"
refused "expired token"               "$(mint "$(claims ${REPO_ID} refs/heads/main push "$GOOD_WF" self-hosted "$AUD" -60)")"
refused "GitLab issuer at the GitHub mount" "$(mint "$(claims ${REPO_ID} refs/heads/main push "$GOOD_WF" self-hosted "$AUD" 300 https://gitlab.com)")"
refused "token signed by another key" "$(mint "$(ok)" "${WORK}/gl.key")"
if VAULT_AUTH_PATH=jwt-gitlab VAULT_ID_TOKEN="$(mint "$(ok)")" "${S}/auth/vault-login.sh" >/dev/null 2>&1; then
  fail "GitHub token accepted at the GitLab mount"; else pass "GitHub token refused at the GitLab mount"; fi

echo "--- what the CI token can do"
TTL=$(VAULT_TOKEN="${ADMIN_TOKEN}" ${VAULT_CLI:-vault} write -field=ttl auth/token/lookup token="${TOKEN}")
if [ "${TTL}" -le 300 ]; then pass "token lives ${TTL}s (max 5 min)"
else fail "token ttl ${TTL}"; fi
head -c 50000 /dev/urandom > "${WORK}/app.tar.gz"
VAULT_TOKEN="${TOKEN}" "${S}/sign/vault-sign-blob.sh" "${WORK}/app.tar.gz" >/dev/null || fail "CI token cannot sign"; pass "CI token can sign"
VAULT_TOKEN="${ADMIN_TOKEN}" "${S}/sign/vault-export-pubkey.sh" "${WORK}/release-blob.pub" >/dev/null
"${S}/verify/verify-blob.sh" "${WORK}/app.tar.gz" "${WORK}/app.tar.gz.sig" "${WORK}/release-blob.pub" >/dev/null || fail "verify"
pass "signature verifies with the SAME public key GitLab's signatures use"
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")
code() { curl -sS "${CA_ARGS[@]}" -o /dev/null -w '%{http_code}' -H "X-Vault-Token: ${TOKEN}" "$@"; }
if [ "$(code "${VAULT_ADDR}/v1/transit/keys/release-blob")" = 403 ]; then pass "CI token cannot read the key"
else fail "CI token can read the key"; fi
if [ "$(code -X POST "${VAULT_ADDR}/v1/transit/keys/release-blob/rotate")" = 403 ]; then pass "CI token cannot rotate"
else fail "CI token can rotate"; fi
echo "ALL CHECKS PASSED"
