#!/usr/bin/env bash
# Issue a server certificate from the EXISTING homelab CA (MCO-95). Never creates or changes a CA.
#   issue-server-cert.sh <ca.key> <dns name> <ip> <out_dir>
#   issue-server-cert.sh /media/usb/ca.key nexus.homelab.local 10.0.0.182 ~/nexus-tls
# Out: <out_dir>/<first part of the name>.key and .crt, for example nexus.key and nexus.crt
# Env: CA_CERT (default ci/keys/homelab-ca.crt, the CA certificate that CI pins)
# Run it where the CA key is. The CA key is only read; keep it off the server.
set -euo pipefail
usage="usage: issue-server-cert.sh <ca.key> <dns name> <ip> <out_dir>"
CA_KEY="${1:?$usage}"; DNS="${2:?$usage}"; IP="${3:?$usage}"; OUT="${4:?$usage}"
CA_CERT="${CA_CERT:-$(dirname "$0")/../../ci/keys/homelab-ca.crt}"
[[ "$DNS" =~ ^[a-z0-9.-]+$ && "$IP" =~ ^[0-9.]+$ ]] || { echo "Bad name or IPv4 address: '$DNS' '$IP'" >&2; exit 2; }
NAME="${DNS%%.*}"
umask 077

if [ "$(openssl pkey -in "$CA_KEY" -pubout)" != "$(openssl x509 -in "$CA_CERT" -noout -pubkey)" ]; then
  echo "Refusing: $CA_KEY is not the key of $CA_CERT. Clients would not trust the certificate." >&2; exit 1
fi
mkdir -p "$OUT"
[ ! -e "$OUT/$NAME.key" ] || { echo "Refusing to overwrite $OUT/$NAME.key: use an empty folder." >&2; exit 1; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$WORK/server.key"
openssl req -new -key "$WORK/server.key" -subj "/CN=$DNS" -out "$WORK/server.csr"
cat > "$WORK/ext.cnf" <<EXT
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectAltName=DNS:$DNS,IP:$IP,IP:127.0.0.1
EXT
# 397 days, like Vault's certificate. Random serial: no serial file to keep next to the CA key.
openssl x509 -req -in "$WORK/server.csr" -CA "$CA_CERT" -CAkey "$CA_KEY" -set_serial "0x$(openssl rand -hex 16)" \
  -days 397 -sha256 -extfile "$WORK/ext.cnf" -out "$WORK/server.crt" 2>/dev/null
openssl verify -CAfile "$CA_CERT" -verify_hostname "$DNS" "$WORK/server.crt" >/dev/null
install -m 600 "$WORK/server.key" "$OUT/$NAME.key"
install -m 644 "$WORK/server.crt" "$OUT/$NAME.crt"
echo "Issued $OUT/$NAME.crt for $DNS and $IP, valid until $(openssl x509 -in "$OUT/$NAME.crt" -noout -enddate | cut -d= -f2)"
