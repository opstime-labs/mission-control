#!/usr/bin/env bash
# One-time Vault setup for certificate-based firmware signing (MCO-97). Run as a Vault admin, never from CI.
# Separate from bootstrap.sh on purpose: it adds its own mount, policy and login role, and changes nothing
# that the image and release signing use.
#   setup-firmware-pki.sh csr <request.csr>            create the intermediate CA key inside Vault
#   (sign the request with the offline root: infra/vault/firmware-root.sh sign ...)
#   setup-firmware-pki.sh install <intermediate.crt> <root.crt>    load the certificate, add role and policy
# "install" can be run again. Vault issues nothing in the first 30 seconds of a new intermediate, because
# build certificates are backdated by that much for clock differences.
# Env: VAULT_ADDR, VAULT_TOKEN (admin), VAULT_CLI (default: vault)
#      GITLAB_PROJECT_ID   install only; the same numeric id as for bootstrap.sh
#      VAULT_AUDIENCE      default https://vault.homelab.local:8200 (must match id_tokens.aud)
set -euo pipefail
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
VAULT_CLI="${VAULT_CLI:-vault}"
V() { ${VAULT_CLI} "$@"; }
HERE="$(cd "$(dirname "$0")" && pwd)"
MOUNT=pki-firmware
JWT_PATH=jwt-gitlab
usage() { echo "usage: $0 csr <request.csr> | install <intermediate.crt> <root.crt>" >&2; exit 2; }
has_issuer() { V list "${MOUNT}/issuers" >/dev/null 2>&1; }

case "${1:-}" in
  csr)
    [ $# -eq 2 ] || usage
    V secrets list -format=json | grep "\"${MOUNT}/\"" >/dev/null \
      || V secrets enable -path="${MOUNT}" -max-lease-ttl=26280h pki   # 3 years, like the intermediate
    if has_issuer; then echo "Refusing: ${MOUNT} already has a CA. To replace it, see docs/firmware-signing.md." >&2; exit 1; fi
    # "internal": the key is created in Vault and cannot be read out
    V write -field=csr "${MOUNT}/intermediate/generate/internal" \
      common_name="MissionControl Firmware Signing CA" key_type=ec key_bits=384 > "$2"
    echo "Wrote $2. Sign it with infra/vault/firmware-root.sh, then run: $0 install" ;;
  install)
    [ $# -eq 3 ] || usage
    : "${GITLAB_PROJECT_ID:?set GITLAB_PROJECT_ID (numeric)}"
    openssl verify -x509_strict -CAfile "$3" "$2" >/dev/null || { echo "$2 was not signed by $3" >&2; exit 1; }
    V auth list -format=json | grep "\"${JWT_PATH}/\"" >/dev/null || { echo "No ${JWT_PATH}/ login in Vault: run bootstrap.sh first" >&2; exit 1; }
    V write "${MOUNT}/intermediate/set-signed" certificate=- < "$2" >/dev/null
    # The role decides what a build certificate is. Name, purpose and CA flag in the request are ignored.
    V write "${MOUNT}/roles/firmware-release" - >/dev/null <<'JSON'
{
  "allowed_domains": ["mission-control-firmware"],
  "allow_bare_domains": true,
  "allow_subdomains": false,
  "allow_localhost": false,
  "allow_ip_sans": false,
  "enforce_hostnames": false,
  "cn_validations": ["disabled"],
  "use_csr_common_name": false,
  "use_csr_sans": false,
  "server_flag": false,
  "client_flag": false,
  "code_signing_flag": true,
  "key_usage": ["DigitalSignature"],
  "key_type": "ec",
  "key_bits": 256,
  "ttl": "10m",
  "max_ttl": "10m",
  "not_before_duration": "30s"
}
JSON
    V policy write ci-firmware-cert - < "${HERE}/policies/ci-firmware-cert.hcl" >/dev/null
    # Same conditions as the release role in bootstrap.sh, but its token can only request this certificate.
    V write "auth/${JWT_PATH}/role/mission-control-firmware" - >/dev/null <<JSON
{
  "role_type": "jwt",
  "user_claim": "sub",
  "bound_audiences": ["${VAULT_AUDIENCE:-https://vault.homelab.local:8200}"],
  "bound_claims_type": "string",
  "bound_claims": {
    "project_id": "${GITLAB_PROJECT_ID}",
    "ref": "main",
    "ref_type": "branch",
    "ref_protected": "true"
  },
  "token_policies": ["ci-firmware-cert"],
  "token_no_default_policy": true,
  "token_type": "batch",
  "token_ttl": "5m",
  "token_max_ttl": "5m"
}
JSON
    echo "Done: ${MOUNT}/sign/firmware-release, login role ${JWT_PATH}/mission-control-firmware, project ${GITLAB_PROJECT_ID}." ;;
  *) usage ;;
esac
