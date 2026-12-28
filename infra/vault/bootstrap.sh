#!/usr/bin/env bash
# One-time (idempotent) Vault setup for release signing. Run as a Vault admin, never from CI.
#   - transit engine + non-exportable keys: Ed25519 "release-blob" (tarball manifest),
#     ECDSA P-256 "cosign" (container image, used by cosign via hashivault://cosign)
#     Ed25519 "firmware" (older firmware images, MCO-80). No CI job can use it: firmware is signed with
#     certificates now, set up by setup-firmware-pki.sh (MCO-97)
#   - policies ci-sign-release-blob, ci-sign-image (sign with that key, nothing else)
#   - file audit device (every request logged, values HMAC'd)
#   - JWT auth for GitLab CI: only protected `main` of ONE project can log in
#   - optional JWT auth for GitHub Actions (second signer, same keys): only a push to `main` of
#     ONE repository, running OUR workflow file on a self-hosted runner, can log in
# Env:  VAULT_ADDR, VAULT_TOKEN (admin), VAULT_CLI (default: vault)
#       GITLAB_PROJECT_ID  numeric id (Settings > General). Bound instead of the path:
#                          a path can be renamed and later re-registered by someone else.
#       GITLAB_URL         default https://gitlab.com (issuer + OIDC discovery)
#       VAULT_AUDIENCE     default https://vault.homelab.local:8200 (must match id_tokens.aud)
#       JWT_VALIDATION_PUBKEY_FILE  tests only: trust this PEM instead of GitLab's JWKS
#       GITHUB_REPOSITORY_ID  numeric id (gh api repos/OWNER/REPO --jq .id); unset = no GitHub signer
#       GITHUB_REPOSITORY     default opstime-labs/mission-control (pins the workflow file path)
#       GITHUB_WORKFLOW_FILE  default .github/workflows/mission-control-ci-cd.yml
#       GITHUB_JWT_VALIDATION_PUBKEY_FILE  tests only: trust this PEM instead of GitHub's JWKS
#       AZURE_ORG_ID AZURE_PROJECT_ID AZURE_DEFINITION_ID  GUIDs + pipeline id; unset = no Azure signer
#       AZURE_REPOSITORY      default opstime-labs/mission-control
#       AZURE_JWKS_URL        use this instead of OIDC discovery if discovery is unreachable
#       AZURE_JWT_VALIDATION_PUBKEY_FILE   tests only: trust this PEM instead of Azure's JWKS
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
V secrets list -format=json | grep '"transit/"' >/dev/null || V secrets enable transit
V read transit/keys/release-blob >/dev/null 2>&1 || V write -f transit/keys/release-blob type=ed25519
V write transit/keys/release-blob/config deletion_allowed=false >/dev/null   # nobody can delete it by accident
# ECDSA P-256: the key type tested with cosign v3.1.6 hashivault:// (ci/tests/vault-cosign-image-test.sh)
V read transit/keys/cosign >/dev/null 2>&1 || V write -f transit/keys/cosign type=ecdsa-p256
V write transit/keys/cosign/config deletion_allowed=false >/dev/null
V read transit/keys/firmware >/dev/null 2>&1 || V write -f transit/keys/firmware type=ed25519
V write transit/keys/firmware/config deletion_allowed=false >/dev/null

echo "--> policy"
V policy write ci-sign-release-blob - < "${HERE}/policies/ci-sign-release-blob.hcl"
V policy write ci-sign-image - < "${HERE}/policies/ci-sign-image.hcl"
V policy delete ci-sign-firmware >/dev/null   # its CI access ended with MCO-97

echo "--> audit log"
V audit list 2>/dev/null | grep '^file/' >/dev/null || V audit enable file file_path=/vault/logs/audit.log

echo "--> GitLab JWT auth at ${JWT_PATH}/"
V auth list -format=json | grep "\"${JWT_PATH}/\"" >/dev/null || V auth enable -path="${JWT_PATH}" jwt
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
echo "GitLab role: ${JWT_PATH}/${ROLE}, audience ${AUD}, project ${GITLAB_PROJECT_ID}, ref main (protected)."

if [ -n "${GITHUB_REPOSITORY_ID:-}" ]; then
  # Separate mount: a Vault JWT mount trusts exactly one issuer.
  GH_PATH="jwt-github"
  GH_ISS="https://token.actions.githubusercontent.com"
  GH_REPO="${GITHUB_REPOSITORY:-opstime-labs/mission-control}"
  GH_WF="${GITHUB_WORKFLOW_FILE:-.github/workflows/mission-control-ci-cd.yml}"
  echo "--> GitHub Actions JWT auth at ${GH_PATH}/"
  V auth list -format=json | grep "\"${GH_PATH}/\"" >/dev/null || V auth enable -path="${GH_PATH}" jwt
  if [ -n "${GITHUB_JWT_VALIDATION_PUBKEY_FILE:-}" ]; then
    V write "auth/${GH_PATH}/config" bound_issuer="${GH_ISS}" \
      jwt_validation_pubkeys="$(cat "${GITHUB_JWT_VALIDATION_PUBKEY_FILE}")"
  else
    # Vault fetches GitHub's signing keys from here: it needs outbound HTTPS to this host.
    V write "auth/${GH_PATH}/config" bound_issuer="${GH_ISS}" oidc_discovery_url="${GH_ISS}"
  fi
  # GitHub tokens have no ref_protected claim: the `main` ruleset (PR + required checks) is the
  # control that makes "ref=main" mean "reviewed and tested". repository_id, not the name: a name
  # can be renamed and re-registered. job_workflow_ref: only OUR workflow file on main can sign.
  V write "auth/${GH_PATH}/role/${ROLE}" - <<JSON
{
  "role_type": "jwt",
  "user_claim": "sub",
  "bound_audiences": ["${AUD}"],
  "bound_claims_type": "string",
  "bound_claims": {
    "repository_id": "${GITHUB_REPOSITORY_ID}",
    "ref": "refs/heads/main",
    "ref_type": "branch",
    "event_name": "push",
    "job_workflow_ref": "${GH_REPO}/${GH_WF}@refs/heads/main",
    "runner_environment": "self-hosted"
  },
  "token_policies": ["ci-sign-release-blob", "ci-sign-image"],
  "token_no_default_policy": true,
  "token_type": "batch",
  "token_ttl": "5m",
  "token_max_ttl": "5m"
}
JSON
  echo "GitHub role: ${GH_PATH}/${ROLE}, repo id ${GITHUB_REPOSITORY_ID}, push to main, workflow ${GH_WF}."
fi
if [ -n "${AZURE_ORG_ID:-}" ]; then
  : "${AZURE_PROJECT_ID:?}" "${AZURE_DEFINITION_ID:?}"
  AZ_PATH="jwt-azure"
  AZ_ISS="https://vstoken.dev.azure.com/${AZURE_ORG_ID}"
  echo "--> Azure Pipelines JWT auth at ${AZ_PATH}/"
  V auth list -format=json | grep "\"${AZ_PATH}/\"" >/dev/null || V auth enable -path="${AZ_PATH}" jwt
  if [ -n "${AZURE_JWT_VALIDATION_PUBKEY_FILE:-}" ]; then
    V write "auth/${AZ_PATH}/config" bound_issuer="${AZ_ISS}" \
      jwt_validation_pubkeys="$(cat "${AZURE_JWT_VALIDATION_PUBKEY_FILE}")"
  elif [ -n "${AZURE_JWKS_URL:-}" ]; then
    V write "auth/${AZ_PATH}/config" bound_issuer="${AZ_ISS}" jwks_url="${AZURE_JWKS_URL}"
  else
    V write "auth/${AZ_PATH}/config" bound_issuer="${AZ_ISS}" oidc_discovery_url="${AZ_ISS}"
  fi
  # Azure's claims are undocumented and not a contract (they may change: then login fails closed).
  # def_id pins the pipeline DEFINITION, not its YAML file: project admins could repoint it.
  # Audience is fixed by Azure (api://AzureADTokenExchange), not Vault-specific.
  V write "auth/${AZ_PATH}/role/${ROLE}" - <<JSON
{
  "role_type": "jwt",
  "user_claim": "sub",
  "bound_audiences": ["api://AzureADTokenExchange"],
  "bound_claims_type": "string",
  "bound_claims": {
    "org_id": "${AZURE_ORG_ID}",
    "prj_id": "${AZURE_PROJECT_ID}",
    "def_id": "${AZURE_DEFINITION_ID}",
    "rpo_id": "${AZURE_REPOSITORY:-opstime-labs/mission-control}",
    "rpo_ref": "refs/heads/main"
  },
  "token_policies": ["ci-sign-release-blob", "ci-sign-image"],
  "token_no_default_policy": true,
  "token_type": "batch",
  "token_ttl": "5m",
  "token_max_ttl": "5m"
}
JSON
  echo "Azure role: ${AZ_PATH}/${ROLE}, project ${AZURE_PROJECT_ID}, pipeline ${AZURE_DEFINITION_ID}, ref main."
fi
echo "Bootstrap done."
