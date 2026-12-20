#!/usr/bin/env bash
# Level 3, step 4 proof: cosign signs an image BY DIGEST with the Vault key (hashivault://cosign),
# the pinned public key verifies it, a different key does not, and a sign-only token cannot export.
# Usage: vault-cosign-image-test.sh --throwaway <registry/repo@sha256:...> <cosign-pub-out.pem>
# Env:   VAULT_ADDR, VAULT_CACERT, VAULT_TOKEN (admin, for export only), CI_VAULT_TOKEN (sign-only),
#        REGISTRY_HOST, NEXUS_USER, NEXUS_PASS, COSIGN_IMAGE   (same as the pipeline)
set -euo pipefail
[ "${1:-}" = "--throwaway" ] || { echo "Refusing: pass --throwaway (test Vault + test registry only)" >&2; exit 2; }
REF="${2:?image@sha256:digest}"; PUB="${3:?public key output path}"
: "${CI_VAULT_TOKEN:?sign-only token}"
S="$(cd "$(dirname "$0")/../scripts" && pwd)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }

TRANSIT_KEY=cosign "${S}/sign/vault-export-pubkey.sh" "${PUB}"
VAULT_TOKEN="${CI_VAULT_TOKEN}" "${S}/sign/sign-image.sh" "${REF}" >/dev/null || fail "sign-only token could not sign"
pass "image signed by digest via hashivault://cosign"
"${S}/verify/verify-image.sh" "${REF}" "${PUB}" >/dev/null 2>&1 || fail "pinned key did not verify"
pass "pinned Vault public key verifies the image"
OTHER="$(mktemp)"; trap 'rm -f "${OTHER}"' EXIT
openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl ec -pubout -out "${OTHER}" 2>/dev/null
if "${S}/verify/verify-image.sh" "${REF}" "${OTHER}" >/dev/null 2>&1; then fail "another key verified"; fi
pass "a different public key is refused"
CA_ARGS=(); [ -n "${VAULT_CACERT:-}" ] && CA_ARGS=(--cacert "${VAULT_CACERT}")
code() { curl -sS "${CA_ARGS[@]}" -o /dev/null -w '%{http_code}' -H "X-Vault-Token: ${CI_VAULT_TOKEN}" "$@"; }
[ "$(code "${VAULT_ADDR}/v1/transit/export/signing-key/cosign")" = 403 ] || fail "export not denied"
pass "sign-only token cannot export the cosign key"
[ "$(code -X POST "${VAULT_ADDR}/v1/transit/keys/cosign/rotate")" = 403 ] || fail "rotate not denied"
pass "sign-only token cannot rotate the cosign key"
echo "ALL CHECKS PASSED"
