#!/usr/bin/env bash
# One-time (idempotent) Vault setup for release signing. Run as a Vault admin, never from CI.
#   - transit engine + non-exportable keys: Ed25519 "release-blob" (tarball manifest),
#     ECDSA P-256 "cosign" (container image, used by cosign via hashivault://cosign)
#   - policies ci-sign-release-blob, ci-sign-image (sign with that key, nothing else)
#   - file audit device (every request logged, values HMAC'd)
#   - JWT auth for GitLab CI: only protected `main` of ONE project can log in
# Env:  VAULT_ADDR, VAULT_TOKEN (admin), VAULT_CLI (default: vault)
#       GITLAB_PROJECT_ID  numeric id (Settings > General). Bound instead of the path:
#                          a path can be renamed and later re-registered by someone else.
#       GITLAB_URL         default https://gitlab.com (issuer + OIDC discovery)
#       VAULT_AUDIENCE     default https://vault.homelab.local:8200 (must match id_tokens.aud)
#       JWT_VALIDATION_PUBKEY_FILE  tests only: trust this PEM instead of GitLab's JWKS
set -euo pipefail
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}" "${GITLAB_PROJECT_ID:?set GITLAB_PROJECT_ID (numeric)}"
VAULT_CLI="${VAULT_CLI:-vault}"
V() { ${VAULT_CLI} "$@"; }
HERE="$(cd "$(dirname "$0")" && pwd)"
GITLAB_URL="${GITLAB_URL:-https://gitlab.com}"
AUD="${VAULT_AUDIENCE:-https://vault.homelab.local:8200}"
JWT_PATH="jwt-gitlab"
ROLE="mission-control-release"

echo "--> transit engine and signing key"
V secrets list -format=json | grep -q '"transit/"' || V secrets enable transit
V read transit/keys/release-blob >/dev/null 2>&1 || V write -f transit/keys/release-blob type=ed25519
V write transit/keys/release-blob/config deletion_allowed=false >/dev/null   # nobody can delete it by accident
# ECDSA P-256: the key type tested with cosign v3.1.6 hashivault:// (ci/tests/vault-cosign-image-test.sh)
V read transit/keys/cosign >/dev/null 2>&1 || V write -f transit/keys/cosign type=ecdsa-p256
V write transit/keys/cosign/config deletion_allowed=false >/dev/null

echo "--> policy"
V policy write ci-sign-release-blob - < "${HERE}/policies/ci-sign-release-blob.hcl"
V policy write ci-sign-image - < "${HERE}/policies/ci-sign-image.hcl"

echo "--> audit log"
V audit list 2>/dev/null | grep -q '^file/' || V audit enable file file_path=/vault/logs/audit.log

echo "--> GitLab JWT auth at ${JWT_PATH}/"
V auth list -format=json | grep -q "\"${JWT_PATH}/\"" || V auth enable -path="${JWT_PATH}" jwt
if [ -n "${JWT_VALIDATION_PUBKEY_FILE:-}" ]; then
  V write "auth/${JWT_PATH}/config" bound_issuer="${GITLAB_URL}" \
    jwt_validation_pubkeys="$(cat "${JWT_VALIDATION_PUBKEY_FILE}")"
else
  V write "auth/${JWT_PATH}/config" bound_issuer="${GITLAB_URL}" oidc_discovery_url="${GITLAB_URL}"
fi

V write "auth/${JWT_PATH}/role/${ROLE}" - <<JSON
{
  "role_type": "jwt",
  "user_claim": "sub",
  "bound_audiences": ["${AUD}"],
  "bound_claims_type": "string",
  "bound_claims": {
    "project_id": "${GITLAB_PROJECT_ID}",
    "ref": "main",
    "ref_type": "branch",
    "ref_protected": "true"
  },
  "token_policies": ["ci-sign-release-blob", "ci-sign-image"],
  "token_no_default_policy": true,
  "token_type": "batch",
  "token_ttl": "5m",
  "token_max_ttl": "5m"
}
JSON
echo "Bootstrap done. Role: ${JWT_PATH}/${ROLE}, audience ${AUD}, project ${GITLAB_PROJECT_ID}, ref main (protected)."
