#!/usr/bin/env bash
# Certificate lifecycle on a small throwaway PKI (step-ca): issue, renew, revoke (MCO-80).
# Every step checks its own result, so this is the demo and the test..
#   infra/step-ca/pki-demo.sh
# Runs in one container without network and deletes everything at the end. A learning lab: nothing in
# MissionControl uses these certificates. See docs/pki-lab.md.
# Needs Docker and openssl. Set KEEP_DIR=<empty dir> to keep the certificates and the CRL (no CA keys).
set -euo pipefail
STEP_CA_IMAGE="${STEP_CA_IMAGE:-smallstep/step-ca:0.31.0@sha256:6ff9152b060fda4002b866be24f483d2ec306e73ddcf5be7a6b0dea0c4da296a}"
LAB="$(mktemp -d)"
trap 'rm -rf "${LAB}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "${LAB}/run.sh" <<'IN'
set -euo pipefail
export STEPPATH=/lab/ca HOME=/lab; cd /lab; umask 077
CA=(--ca-url https://localhost:9000 --root ca/certs/root_ca.crt)
head -c 24 /dev/urandom | base64 > pw
echo "--- 1. Create the CA: root -> intermediate (signs the certificates)"
mkdir -p ca
step ca init --name "MissionControl Lab" --deployment-type standalone --dns localhost --address 127.0.0.1:9000 \
  --provisioner lab --password-file pw --provisioner-password-file pw > init.log 2>&1 || { cat init.log; exit 1; }
# The root key's work is done. In real life it goes offline here; the CA runs with the intermediate key only.
mkdir offline && mv ca/secrets/root_ca_key offline/
# Short lifetimes, and a certificate revocation list (CRL) that is updated on every revoke. The template puts
# the CRL's address into every certificate; without it, openssl rejects step-ca's CRL ("different CRL scope").
CRL_URL=https://localhost:9000/1.0/crl
cat > leaf.tpl <<TPL
{ "subject": {{ toJson .Subject }}, "sans": {{ toJson .SANs }},
  "keyUsage": ["digitalSignature"], "extKeyUsage": ["serverAuth", "clientAuth"],
  "crlDistributionPoints": ["${CRL_URL}"] }
TPL
jq --arg url "${CRL_URL}" '.authority.provisioners[0].options.x509.templateFile = "/lab/leaf.tpl"
    | .authority.claims = {minTLSCertDuration: "5m", defaultTLSCertDuration: "1h", maxTLSCertDuration: "24h"}
    | .crl = {enabled: true, generateOnRevoke: true, cacheDuration: "24h", idpURL: $url}' ca/config/ca.json > ca.json && mv ca.json ca/config/ca.json
step-ca --password-file pw ca/config/ca.json > ca.log 2>&1 &
for _ in $(seq 50); do step ca health "${CA[@]}" >/dev/null 2>&1 && break; sleep 0.2; done
step ca health "${CA[@]}" >/dev/null || { cat ca.log; exit 1; }

echo "--- 2. Issue a certificate for a device"
step ca certificate "${CA[@]}" --provisioner lab --provisioner-password-file pw pi.lab.local pi.crt pi.key >/dev/null 2>&1
cp pi.crt issued.crt
if step ca certificate "${CA[@]}" --provisioner lab --provisioner-password-file pw --not-after 48h long.lab.local long.crt long.key > long.log 2>&1
then echo "FAIL: 48h certificate issued"; exit 1; else echo "PASS: a 48h certificate is refused (maximum 24h)"; fi

echo "--- 3. Renew it, authenticating with the certificate itself (no password)"
sleep 1; step ca renew --force "${CA[@]}" pi.crt pi.key >/dev/null 2>&1
cp pi.crt renewed.crt

echo "--- 4. Revoke it, then try to renew"
step ca revoke "${CA[@]}" --cert pi.crt --key pi.key --reasonCode 1 --reason "lab: key compromise" >/dev/null 2>&1
if step ca renew --force "${CA[@]}" pi.crt pi.key > renew.log 2>&1
then echo "FAIL: revoked certificate was renewed"; exit 1; elif grep -q "certificate has been revoked" ca.log renew.log; then echo "PASS: the CA refuses to renew it: certificate has been revoked"
else echo "FAIL: renewal failed for another reason"; cat renew.log; exit 1; fi
curl -sf --cacert ca/certs/root_ca.crt "${CRL_URL}" -o crl.der
IN
docker run --rm --network none --user "$(id -u):$(id -g)" -v "${LAB}:/lab" --entrypoint bash "${STEP_CA_IMAGE}" /lab/run.sh

cd "${LAB}"
# pi.crt = leaf + intermediate. openssl checks from outside, the way a relying party would.
split() { openssl x509 -in "$1.crt" -out "$1.leaf.pem"; }
split issued; split renewed
cp ca/certs/intermediate_ca.crt int.pem; cp ca/certs/root_ca.crt root.pem
openssl crl -inform DER -in crl.der -out crl.pem
serial() { openssl x509 -in "$1.leaf.pem" -noout -serial | cut -d= -f2; }
check() { openssl verify -CAfile root.pem -untrusted int.pem "$@" 2>&1; }

echo "--- 5. What a relying party sees"
check issued.leaf.pem >/dev/null || fail "issued certificate does not chain to the root"
pass "issued certificate chains to the root, valid until $(openssl x509 -in issued.leaf.pem -noout -enddate | cut -d= -f2)"
[ "$(serial issued)" != "$(serial renewed)" ] || fail "renewal did not change the serial number"
cmp -s <(openssl x509 -in issued.leaf.pem -noout -pubkey) <(openssl x509 -in renewed.leaf.pem -noout -pubkey) || fail "renewal changed the key"
pass "renewal: new serial number and dates, same key"
check renewed.leaf.pem >/dev/null || fail "expected the revoked certificate to verify without a CRL"
pass "WITHOUT a CRL check the revoked certificate still verifies, until it expires"
out="$(openssl verify -crl_check -CRLfile crl.pem -CAfile root.pem -untrusted int.pem renewed.leaf.pem 2>&1)" && fail "revoked certificate passed the CRL check"
[[ "${out}" == *"certificate revoked"* ]] || fail "refused for another reason: ${out}"
pass "WITH the CRL check it is refused: certificate revoked"
openssl verify -crl_check -CRLfile crl.pem -CAfile root.pem -untrusted int.pem issued.leaf.pem >/dev/null 2>&1 \
  || fail "the certificate from before the renewal is revoked too"
pass "revoking the renewed certificate did NOT revoke the one from before the renewal: same key, still valid"
if [ -n "${KEEP_DIR:-}" ]; then cp root.pem int.pem issued.leaf.pem renewed.leaf.pem crl.pem "${KEEP_DIR}/"; echo "Kept in ${KEEP_DIR}"; fi
echo "ALL CHECKS PASSED"
