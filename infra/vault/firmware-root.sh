#!/usr/bin/env bash
# The offline root CA for firmware signing (MCO-97). Run by a person, never from CI.
#   firmware-root.sh create <dir>                      make the root key (passphrase asked) and certificate
#   firmware-root.sh sign <dir> <request.csr> <out.crt>   sign Vault's intermediate CA with it
# <dir>/root.key  private key, encrypted: move it OFFLINE afterwards (USB or password manager)
# <dir>/root.crt  public: commit as ci/keys/firmware-root.crt and install on the Pi
#
# Its own root, not the homelab CA: that one is trusted for TLS, and a TLS certificate must never be able
# to sign firmware. It stays out of Vault, so taking over Vault is not enough to create a new trusted CA.
# Env: FIRMWARE_ROOT_PASS_FILE   tests only: read the passphrase from this file instead of asking
set -euo pipefail
usage() { echo "usage: $0 create <dir> | sign <dir> <request.csr> <out.crt>" >&2; exit 2; }
PASS_OUT=(); PASS_IN=()
if [ -n "${FIRMWARE_ROOT_PASS_FILE:-}" ]; then
  PASS_OUT=(-pass "file:${FIRMWARE_ROOT_PASS_FILE}"); PASS_IN=(-passin "file:${FIRMWARE_ROOT_PASS_FILE}")
fi
umask 077

case "${1:-}" in
  create)
    [ $# -eq 2 ] || usage
    DIR="$2"; mkdir -p "${DIR}"
    if [ -e "${DIR}/root.key" ] || [ -e "${DIR}/root.crt" ]; then
      echo "Refusing: ${DIR} already holds a root. Devices that pin it would not accept a new one." >&2; exit 1
    fi
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -aes-256-cbc "${PASS_OUT[@]}" -out "${DIR}/root.key"
    openssl req -x509 -new -key "${DIR}/root.key" "${PASS_IN[@]}" -sha384 -days 3650 \
      -subj "/CN=MissionControl Firmware Root CA" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:1" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" -out "${DIR}/root.crt"
    chmod 644 "${DIR}/root.crt"
    echo "Root fingerprint: $(openssl x509 -in "${DIR}/root.crt" -noout -fingerprint -sha256 | cut -d= -f2)" ;;
  sign)
    [ $# -eq 4 ] || usage
    DIR="$2"; CSR="$3"; OUT="$4"
    openssl req -in "${CSR}" -noout -verify 2>/dev/null || { echo "Not a valid certificate request: ${CSR}" >&2; exit 1; }
    EXT="$(mktemp)"; trap 'rm -f "${EXT}"' EXIT
    # Decided here, not by the request: a CA for code signing only, that cannot create another CA.
    cat > "${EXT}" <<EXT
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
extendedKeyUsage=codeSigning
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EXT
    openssl x509 -req -in "${CSR}" -CA "${DIR}/root.crt" -CAkey "${DIR}/root.key" "${PASS_IN[@]}" \
      -set_serial "0x$(openssl rand -hex 16)" -days 1095 -sha384 -extfile "${EXT}" -out "${OUT}"
    chmod 644 "${OUT}"
    openssl verify -x509_strict -CAfile "${DIR}/root.crt" "${OUT}" ;;
  *) usage ;;
esac
