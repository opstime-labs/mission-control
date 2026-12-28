#!/usr/bin/env bash
# Certificate-based firmware signing against a real Vault (MCO-97): offline root, intermediate in Vault, CI login,
# signing script, and what the device accepts. GitLab and the timestamp server are simulated with throwaway keys.
# Usage: vault-firmware-pki-test.sh --throwaway     (VAULT_ADDR, VAULT_TOKEN=admin, optional VAULT_CACERT, VAULT_CLI)
# NEVER run against the real homelab Vault: it rewrites auth/jwt-gitlab/config. Takes about a minute.
set -euo pipefail
[ "${1:-}" = "--throwaway" ] || { echo "Refusing: pass --throwaway to confirm this Vault is disposable" >&2; exit 2; }
: "${VAULT_ADDR:?}" "${VAULT_TOKEN:?}"
cd "$(dirname "$0")/../.."
S=ci/scripts; PROJECT_ID=4242; AUD="https://vault.homelab.local:8200"; ADMIN_TOKEN="${VAULT_TOKEN}"
WORK="$(mktemp -d)"; TSA_PID=""
trap '[ -z "${TSA_PID}" ] || kill "${TSA_PID}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
V() { VAULT_TOKEN="${ADMIN_TOKEN}" ${VAULT_CLI:-vault} "$@"; }
# shellcheck source=../scripts/lib/firmware-x509.sh
. "${S}/lib/firmware-x509.sh"

echo "--- setup: offline root, intermediate in Vault"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${WORK}/gitlab.key" 2>/dev/null
openssl pkey -in "${WORK}/gitlab.key" -pubout -out "${WORK}/gitlab.pub"
export GITLAB_PROJECT_ID="${PROJECT_ID}"
JWT_VALIDATION_PUBKEY_FILE="${WORK}/gitlab.pub" infra/vault/bootstrap.sh >/dev/null
RELEASE_ROLE="$(V read -format=json auth/jwt-gitlab/role/mission-control-release | grep -v request_id)"
openssl rand -hex 16 > "${WORK}/pass"; export FIRMWARE_ROOT_PASS_FILE="${WORK}/pass"
infra/vault/firmware-root.sh create "${WORK}/root" >/dev/null
if infra/vault/firmware-root.sh create "${WORK}/root" >/dev/null 2>&1; then fail "root overwritten"; else pass "an existing root is not overwritten"; fi
grep -q 'BEGIN ENCRYPTED PRIVATE KEY' "${WORK}/root/root.key" || fail "root key is not encrypted"; pass "root key is encrypted"
infra/vault/setup-firmware-pki.sh csr "${WORK}/int.csr" >/dev/null
infra/vault/firmware-root.sh sign "${WORK}/root" "${WORK}/int.csr" "${WORK}/int.crt" >/dev/null 2>&1
infra/vault/setup-firmware-pki.sh install "${WORK}/int.crt" "${WORK}/root/root.crt" >/dev/null
infra/vault/setup-firmware-pki.sh install "${WORK}/int.crt" "${WORK}/root/root.crt" >/dev/null && pass "install can run twice"
if infra/vault/setup-firmware-pki.sh csr "${WORK}/x" >/dev/null 2>&1; then fail "second CA created"; else pass "an existing signing CA is not replaced"; fi
[ "${RELEASE_ROLE}" = "$(V read -format=json auth/jwt-gitlab/role/mission-control-release | grep -v request_id)" ] || fail "release role changed"
pass "the release signing role is unchanged"
READY=$(( $(date +%s) + 32 ))   # Vault issues nothing in the first 30 seconds of the CA

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
jwt() {   # jwt <ref> <protected>
  local now h p; now=$(date +%s); h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
  p=$(printf '{"iss":"https://gitlab.com","aud":"%s","sub":"x","project_id":"%s","ref":"%s","ref_type":"branch","ref_protected":"%s","iat":%d,"exp":%d}' \
    "${AUD}" "${PROJECT_ID}" "$1" "$2" "${now}" $((now + 300)) | b64url)
  printf '%s.%s.%s' "$h" "$p" "$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "${WORK}/gitlab.key" -binary | b64url)"
}
login() { VAULT_ROLE=mission-control-firmware VAULT_ID_TOKEN="$(jwt "$1" "$2")" "${S}/auth/vault-login.sh" 2>/dev/null; }

echo "--- who can log in, and what the token can do"
if login feature-x false >/dev/null; then fail "feature branch logged in"; else pass "feature branch refused"; fi
TOKEN="$(login main true)" || fail "protected main could not log in"; pass "protected main gets a token"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "${WORK}/evil.key" -subj "/CN=evil" \
  -addext "basicConstraints=CA:TRUE" -addext "extendedKeyUsage=serverAuth" -out "${WORK}/evil.csr" 2>/dev/null
sleep $(( READY > $(date +%s) ? READY - $(date +%s) : 0 ))
CI() { VAULT_TOKEN="${TOKEN}" ${VAULT_CLI:-vault} "$@"; }
denied() {   # denied <label> <expected reason> <vault arguments>
  local l="$1" want="$2" out; shift 2
  if out="$(CI "$@" < "${WORK}/evil.csr" 2>&1)"; then fail "allowed: $l"; fi
  [[ "${out}" == *"${want}"* ]] || fail "$l: wrong reason: ${out}"; pass "denied: $l"; }
denied "another name"               "not allowed by this role" write pki-firmware/sign/firmware-release csr=- common_name=other
denied "a key made by Vault"        "permission denied" write pki-firmware/issue/firmware-release common_name=mission-control-firmware
denied "signing a request as it is" "permission denied" write pki-firmware/sign-verbatim csr=-
denied "a new CA"                   "permission denied" write pki-firmware/root/sign-intermediate csr=- common_name=x
denied "changing the role"          "permission denied" write pki-firmware/roles/firmware-release max_ttl=1000h
denied "the image signing key"      "permission denied" write transit/sign/cosign/sha2-256 input=eA==
CI write -field=certificate pki-firmware/sign/firmware-release csr=- common_name=mission-control-firmware ttl=48h < "${WORK}/evil.csr" > "${WORK}/evil.crt"
text="$(openssl x509 -in "${WORK}/evil.crt" -noout -text)"
[[ "${text}" == *"CN = mission-control-firmware"* && "${text}" != *evil* && "${text}" != *"CA:TRUE"* && "${text}" != *"TLS Web"* ]] || fail "the request changed the certificate"
if openssl x509 -in "${WORK}/evil.crt" -noout -checkend 660 >/dev/null; then fail "lives longer than 10 minutes"; fi
pass "a request for another name, TLS use, CA rights and 48 hours still gives a 10-minute code signing certificate"

echo "--- sign, then verify as the device does"
python3 ci/tests/lib/test-tsa.py init "${WORK}/tsa"
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 ci/tests/lib/test-tsa.py serve "${WORK}/tsa" "${PORT}" & TSA_PID=$!
export FIRMWARE_TSA_URL="http://127.0.0.1:${PORT}/" FIRMWARE_TSA_ROOT="${WORK}/tsa/root.crt" FIRMWARE_ROOT_CERT="${WORK}/root/root.crt"
head -c 5000 /dev/urandom > "${WORK}/fw.payload"
{ printf 'format=mission-control-fw-v1\nproduct=mission-control-sensor\ncompatible=raspberrypi,400\nversion=1.0\nsecurity_version=1\npayload_size=5000\npayload_sha256=%s\n' \
    "$(sha256sum "${WORK}/fw.payload" | cut -d' ' -f1)"; head -c 1024 /dev/zero | tr '\0' '\n'; } > "${WORK}/h"
head -c 1024 "${WORK}/h" > "${WORK}/fw.header"
sign() { VAULT_TOKEN="${TOKEN}" "${S}/sign/sign-firmware-x509.sh" "${WORK}/fw.header" 2>&1; }
verify() { "${S}/verify/verify-firmware.sh" "$1" "${2:-${FIRMWARE_ROOT_CERT}}" 2>&1; }
out="$(sign)" || fail "sign: ${out}"; pass "signed: $(grep 'signed by' <<< "${out}")"
[ -z "$(find /dev/shm -maxdepth 1 -name 'fw-sign.*')" ] || fail "key folder left behind"; pass "nothing left in memory storage"

out="$(FIRMWARE_CERT_TTL=2s sign)" || fail "short certificate: ${out}"
sleep 4; out="$(verify "${WORK}/fw.img")" || fail "refused after the certificate expired: ${out}"
pass "signed in time, checked after the certificate expired: accepted"
if out="$(FIRMWARE_CERT_TTL=2s FIRMWARE_TSA_URL="${FIRMWARE_TSA_URL}slow" sign)"; then fail "a stolen, expired key was accepted"; fi
[[ "${out}" == *"certificate chain is not valid"* ]] || fail "wrong reason: ${out}"
pass "key used after its certificate expired: refused"
if out="$(FIRMWARE_TSA_URL=http://127.0.0.1:1 sign)"; then fail "signed without a timestamp"; fi
[[ "${out}" == *"No timestamp from"* ]] || fail "wrong reason: ${out}"; pass "no timestamp server: the job fails"
if out="$(FIRMWARE_TSA_ROOT=ci/keys/timestamp-root.crt sign)"; then fail "unknown timestamp server accepted"; fi
[[ "${out}" == *"timestamp does not verify"* ]] || fail "wrong reason: ${out}"; pass "unknown timestamp server: the job fails"

echo "--- certificates from our own CA that must not sign firmware"
CA_IMG() {   # CA_IMG <role> <name> <expected reason>: a real certificate from the same CA, real timestamp
  V write -field=certificate "pki-firmware/sign/$1" csr=- common_name="$2" < "${WORK}/evil.csr" > "${WORK}/o.crt"
  openssl x509 -in "${WORK}/o.crt" -outform DER -out "${WORK}/o.der"; openssl x509 -in "${WORK}/int.crt" -outform DER -out "${WORK}/int.der"
  openssl dgst -sha256 -sign "${WORK}/evil.key" -out "${WORK}/o.sig" "${WORK}/fw.header"
  python3 ci/tests/lib/test-tsa.py stamp "${WORK}/tsa" "${WORK}/o.sig" "${WORK}/o.ts"
  fw2_pack "${WORK}/o.sig" "${WORK}/o.der" "${WORK}/int.der" "${WORK}/o.ts" "${WORK}/fw.header" "${WORK}/fw.payload" "${WORK}/o.img"
  if out="$(verify "${WORK}/o.img")"; then fail "$1 accepted"; fi
  [[ "${out}" == *"$3"* ]] || fail "$1: wrong reason: ${out}"; pass "$1: ${out}"
}
common=(key_type=ec key_bits=256 enforce_hostnames=false allow_bare_domains=true use_csr_common_name=false use_csr_sans=false max_ttl=10m)
V write pki-firmware/roles/tls "${common[@]}" allowed_domains=mission-control-firmware >/dev/null
V write pki-firmware/roles/both "${common[@]}" allowed_domains=mission-control-firmware code_signing_flag=true >/dev/null
V write pki-firmware/roles/other-signer "${common[@]}" allowed_domains=other server_flag=false client_flag=false code_signing_flag=true >/dev/null
CA_IMG tls mission-control-firmware "not for code signing only"
CA_IMG both mission-control-firmware "not for code signing only"
CA_IMG other-signer other "belongs to another signer"
echo "ALL CHECKS PASSED"
