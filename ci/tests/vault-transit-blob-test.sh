#!/usr/bin/env bash
# Local proof for Level 3, step 1: sign with a key that never leaves Vault,
# verify with the unchanged openssl verifier, and show what a CI token can NOT do.
#
# Needs a THROWAWAY dev Vault (in-memory, data lost on stop). Never point this at a real Vault.
#   docker run -d --name vault-dev --cap-add IPC_LOCK -p 127.0.0.1:8200:8200 \
#     -e VAULT_DEV_ROOT_TOKEN_ID=dev-only-root hashicorp/vault:2.2.2
#   export VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=dev-only-root
#   export VAULT_CLI="docker exec -i -e VAULT_TOKEN -e VAULT_ADDR=http://127.0.0.1:8200 vault-dev vault"
#   ci/tests/vault-transit-blob-test.sh
#   docker rm -f vault-dev
set -euo pipefail
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
VAULT_CLI="${VAULT_CLI:-vault}"
V() { ${VAULT_CLI} "$@"; }
HERE="$(cd "$(dirname "$0")/.." && pwd)"
S="${HERE}/scripts"
POLICY="${HERE}/../infra/vault/policies/ci-sign-release-blob.hcl"
[ "$(V status -format=json | grep -o '"storage_type": *"[a-z]*"' | grep -o '[a-z]*"$')" = 'inmem"' ] \
  || { echo "Refusing: this test only runs against an in-memory dev Vault" >&2; exit 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "--- setup (as admin)"
V secrets enable transit >/dev/null 2>&1 || true
V write -f transit/keys/release-blob type=ed25519 >/dev/null     # exportable=false (default)
V policy write ci-sign-release-blob - < "${POLICY}" >/dev/null
CI_TOKEN=$(V token create -policy=ci-sign-release-blob -ttl=10m -field=token)
V read -field=exportable transit/keys/release-blob | grep -x false >/dev/null && pass "key is not exportable"

echo "--- export public key (admin, one-time, result gets committed to ci/keys/)"
"${S}/sign/vault-export-pubkey.sh" "${WORK}/release-blob.pub"

echo "--- sign as CI (sign-only token)"
head -c 200000 /dev/urandom > "${WORK}/app.tar.gz"
VAULT_TOKEN="${CI_TOKEN}" "${S}/sign/vault-sign-blob.sh" "${WORK}/app.tar.gz"

echo "--- verify with the existing Level 2 verifier (no Vault needed)"
"${S}/verify/verify-blob.sh" "${WORK}/app.tar.gz" "${WORK}/app.tar.gz.sig" "${WORK}/release-blob.pub" && pass "Vault signature verified by openssl"
"${S}/verify/tamper-test-blob.sh" "${WORK}/app.tar.gz" "${WORK}/app.tar.gz.sig" "${WORK}/release-blob.pub"

echo "--- least privilege: what the CI token must NOT be able to do"
deny() {  # deny <description> <vault args...>
  local d="$1"; shift
  if VAULT_TOKEN="${CI_TOKEN}" V "$@" >/dev/null 2>&1; then fail "CI token could: ${d}"; else pass "CI token cannot ${d}"; fi
}
deny "export the private key"   read transit/export/signing-key/release-blob
deny "read key metadata"        read transit/keys/release-blob
deny "rotate the key"           write -f transit/keys/release-blob/rotate
deny "make the key exportable"  write transit/keys/release-blob/config exportable=true
deny "create its own key"       write -f transit/keys/attacker type=ed25519
V write -f transit/keys/other type=ed25519 >/dev/null
deny "sign with another key"    write transit/sign/other input=aGVsbG8=
deny "read KV secrets"          kv get secret/anything

echo "--- rotation: old signatures still verify with the old pinned key"
V write -f transit/keys/release-blob/rotate >/dev/null
VAULT_TOKEN="${CI_TOKEN}" "${S}/sign/vault-sign-blob.sh" "${WORK}/app.tar.gz" | grep 'v2' >/dev/null && pass "new signatures use key v2"
if "${S}/verify/verify-blob.sh" "${WORK}/app.tar.gz" "${WORK}/app.tar.gz.sig" "${WORK}/release-blob.pub" >/dev/null 2>&1; then
  fail "v2 signature verified with the v1 public key"
else pass "v1 public key refuses v2 signature: rotation needs a reviewed ci/keys/ update"; fi

echo "ALL CHECKS PASSED"
