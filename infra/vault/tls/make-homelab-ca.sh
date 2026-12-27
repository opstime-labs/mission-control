#!/usr/bin/env bash
# Create a small homelab CA and a TLS server cert for Vault.
# Usage: make-homelab-ca.sh <out_dir> [vault_ip]      (default ip: 10.0.0.182)
# Out:   <out_dir>/ca/ca.key      CA private key: move OFF the server after this (USB / password manager)
#        <out_dir>/ca/ca.crt      CA cert: public, commit as ci/keys/homelab-ca.crt so CI can pin it
#        <out_dir>/server/{vault.key,vault.crt,ca.crt}  copy to /opt/vault/tls on the mini PC
set -euo pipefail
OUT="${1:?usage: make-homelab-ca.sh <out_dir> [vault_ip]}"
IP="${2:-10.0.0.182}"
umask 077
# A second run would replace the CA, and nothing that trusts the old one would accept the new one.
if [ -e "${OUT}/ca/ca.key" ] || [ -e "${OUT}/ca/ca.crt" ]; then
  echo "Refusing: ${OUT}/ca already holds a CA. For another or a renewed certificate: infra/tls/issue-server-cert.sh" >&2
  exit 1
fi
mkdir -p "${OUT}/ca" "${OUT}/server"

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${OUT}/ca/ca.key"
openssl req -x509 -new -key "${OUT}/ca/ca.key" -sha256 -days 3650 \
  -subj "/CN=MissionControl Homelab CA" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -out "${OUT}/ca/ca.crt"

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${OUT}/server/vault.key"
openssl req -new -key "${OUT}/server/vault.key" -subj "/CN=vault.homelab.local" -out "${OUT}/server/vault.csr"
cat > "${OUT}/server/ext.cnf" <<EXT
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectAltName=DNS:vault.homelab.local,IP:${IP},IP:127.0.0.1
EXT
# 397 days: the browser maximum for server certs, and forces a yearly renewal habit.
openssl x509 -req -in "${OUT}/server/vault.csr" -CA "${OUT}/ca/ca.crt" -CAkey "${OUT}/ca/ca.key" \
  -CAcreateserial -days 397 -sha256 -extfile "${OUT}/server/ext.cnf" -out "${OUT}/server/vault.crt"
cp "${OUT}/ca/ca.crt" "${OUT}/server/ca.crt"
chmod 644 "${OUT}/ca/ca.crt" "${OUT}/server/ca.crt" "${OUT}/server/vault.crt"
rm -f "${OUT}/server/vault.csr" "${OUT}/server/ext.cnf" "${OUT}/ca/ca.srl"

openssl verify -CAfile "${OUT}/ca/ca.crt" "${OUT}/server/vault.crt"
echo "CA fingerprint: $(openssl x509 -in "${OUT}/ca/ca.crt" -noout -fingerprint -sha256 | cut -d= -f2)"
