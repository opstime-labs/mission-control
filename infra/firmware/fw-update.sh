#!/usr/bin/env bash
# Runs ON THE RASPBERRY PI: verify a signed firmware image, and install it only if it verifies (MCO-80).
#
# Quick overview:
#   Every image is verified in strict order before anything is trusted or unpacked:
#     1. Authentic     — signature checks out (X.509 cert + RFC 3161 timestamp, or legacy Ed25519 key)
#     2. Complete      — exact file size and payload SHA-256 match the signed header
#     3. Right device  — product name and board match /proc/device-tree/compatible
#     4. Anti-rollback — security_version is >= the device's stored rollback counter
#   On install, it copies the image to a root-owned staging dir first (no TOCTOU swap),
#   runs sensor-selftest on the Pi hardware, swaps `current` atomically, and bumps
#   the rollback counter last so a failed install can never lock out the working release.
#
# Usage:
#   fw-update.sh verify  <image>     check only, changes nothing, no root needed
#   fw-update.sh install <image>     check, self-test, then switch to it (root). "-" reads the image from stdin
#   fw-update.sh status              what is installed
#
# Two image formats. Which one this device accepts depends only on what an admin installed, never on the image:
#   root-ca.crt installed   certificate format (MCO-97): 25600-byte block | header | payload. The block holds the
#                           signature, the build certificate, the intermediate and a trusted timestamp in fixed slots.
#   otherwise               64-byte Ed25519 signature | header | payload, checked with firmware.pub.
# Header: 1024 bytes of key=value text. Payload: tar.gz.
# Order matters: the signature is checked first. Header and payload are not parsed or unpacked before that. With
# certificates, openssl does have to read the certificates and the timestamp before anything is trusted.
#
# NOT hardware secure boot. This is a program on a running Linux system. Whoever is root on the Pi can
# replace this script, the public key or the rollback counter. See docs/firmware-signing.md.
#
# Needs bash, openssl 3, coreutils, tar. Paths can be changed by env for tests:

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Configuration, paths & constants
# ------------------------------------------------------------------------------
PUBKEY="${FW_PUBKEY:-/etc/mission-control-fw/firmware.pub}"        # installed by an admin, never by an image
ROOT="${FW_ROOT:-/opt/mission-control-fw}"
ROOT_CA="${FW_ROOT_CA:-/etc/mission-control-fw/root-ca.crt}"        # if present: certificates only
TSA_ROOT="${FW_TSA_ROOT:-/etc/mission-control-fw/timestamp-root.crt}"
STATE="${FW_STATE:-/var/lib/mission-control-fw}"                   # rollback counter
DT="${FW_DT_COMPATIBLE:-/proc/device-tree/compatible}"

SIG_SIZE=64; HEADER_SIZE=1024; MAX_STDIN=67108864   # 64 MiB: a caller must not fill the disk
X509_MAGIC="MCFW-X509-V2"; X509_BLOCK=25600; SIGNER=mission-control-firmware   # layout: ci/scripts/lib/firmware-x509.sh
PRODUCT=mission-control-sensor

WORK=""
trap '[ -z "${WORK}" ] || rm -rf "${WORK}"' EXIT

# ------------------------------------------------------------------------------
# 2. Small helpers
# ------------------------------------------------------------------------------
refuse() { echo "REFUSED: $*" >&2; exit 1; }

# field <name> <regex>: read one header value (only called after signature verification)
field() {
  local v
  [ "$(grep -c "^$1=" "${WORK}/header")" = 1 ] || refuse "header field '$1' missing or repeated"
  v="$(sed -n "s/^$1=//p" "${WORK}/header")"
  [[ "$v" =~ $2 ]] || refuse "header field '$1' has an invalid value"
  printf '%s' "$v"
}

# Read the stored rollback counter; fail closed if the file exists but is unreadable/corrupt
min_security_version() {
  local v=0
  if [ -e "${STATE}/security_version" ]; then v="$(cat "${STATE}/security_version")"; fi
  [[ "$v" =~ ^[0-9]{1,9}$ ]] || refuse "rollback counter is unreadable"   # fail closed
  printf '%s' "$v"
}

# slot <image> <offset> <size> <out>: extract a fixed slot (8-digit length prefix + content + zero padding)
slot() {
  local n
  tail -c +$(($2 + 1)) "$1" | head -c "$3" > "${WORK}/slot" || true
  n="$(head -c 8 "${WORK}/slot" | tr -d '\0')"
  [[ "$n" =~ ^[0-9]{8}$ ]] || refuse "signature block is damaged"
  n=$((10#$n))
  if [ "$n" -eq 0 ] || [ "$n" -gt $(($3 - 8)) ]; then refuse "signature block is damaged"; fi
  tail -c +9 "${WORK}/slot" | head -c "$n" > "$4" || true
}

# ------------------------------------------------------------------------------
# 3. Verify X.509 certificate chain + RFC 3161 trusted timestamp (MCO-97)
#    Everything is checked at the signing time inside the trusted timestamp, so
#    an expired short-lived build cert is fine and the Pi 400's clock (no RTC
#    battery) does not matter. Sets SIGNED_BY.
# ------------------------------------------------------------------------------
verify_certificates() {
  local image="$1" text stamp at
  [ -s "$TSA_ROOT" ] || refuse "no trusted timestamp root at $TSA_ROOT"
  slot "$image" 512 512 "${WORK}/sig"
  slot "$image" 1024 4096 "${WORK}/leaf.der"
  slot "$image" 5120 4096 "${WORK}/int.der"
  slot "$image" 9216 16384 "${WORK}/ts"

  # Convert DER to PEM so each file holds exactly one certificate
  openssl x509 -inform DER -in "${WORK}/leaf.der" -out "${WORK}/leaf.crt" 2>/dev/null || refuse "build certificate is unreadable"
  openssl x509 -inform DER -in "${WORK}/int.der" -out "${WORK}/int.crt" 2>/dev/null || refuse "intermediate certificate is unreadable"

  # 3a. When was it signed? Time is read first, but only trusted once the timestamp verifies.
  text="$(openssl ts -reply -in "${WORK}/ts" -text 2>/dev/null)" || refuse "timestamp is unreadable"
  stamp="$(sed -n 's/^Time stamp: //p' <<< "$text")"
  at="$(LC_ALL=C date -u -d "$stamp" +%s 2>/dev/null)" || refuse "timestamp has no valid time"
  [[ "$stamp" == *GMT && "$at" =~ ^[0-9]+$ ]] || refuse "timestamp has no valid time"
  grep -qix 'Hash Algorithm: sha256' <<< "$text" || refuse "timestamp does not use SHA-256"
  openssl ts -verify -data "${WORK}/sig" -in "${WORK}/ts" -CAfile "$TSA_ROOT" -attime "$at" >/dev/null 2>&1 \
    || refuse "timestamp is not valid for this signature"

  # 3b. Does the certificate lead to our root, and was it valid at that signing time?
  openssl verify -x509_strict -no-CApath -no-CAstore -CAfile "$ROOT_CA" -untrusted "${WORK}/int.crt" -attime "$at" \
    "${WORK}/leaf.crt" >/dev/null 2>&1 || refuse "certificate chain is not valid for the trusted root at the time of signing"

  # 3c. Is it strictly for code signing and issued to the expected signer CN?
  #     (OpenSSL 3.0 `verify` does not enforce the "Code Signing" EKU automatically.)
  [ "$(openssl x509 -in "${WORK}/leaf.crt" -noout -ext extendedKeyUsage 2>/dev/null | sed -n '2,$s/^ *//p')" = "Code Signing" ] \
    || refuse "certificate is not for code signing only"
  [ "$(openssl x509 -in "${WORK}/leaf.crt" -noout -subject -nameopt RFC2253)" = "subject=CN=$SIGNER" ] \
    || refuse "certificate belongs to another signer"

  # 3d. Did that certificate's public key sign the 1024-byte header?
  openssl x509 -in "${WORK}/leaf.crt" -noout -pubkey > "${WORK}/leaf.pub"
  openssl dgst -sha256 -verify "${WORK}/leaf.pub" -signature "${WORK}/sig" "${WORK}/header" >/dev/null 2>&1 \
    || refuse "signature is not valid for the build certificate"
  SIGNED_BY="certificate $(openssl x509 -in "${WORK}/leaf.crt" -noout -serial | cut -d= -f2) on $stamp"
}

# ------------------------------------------------------------------------------
# 4. Verify the full image (authentic -> complete -> right device -> no rollback)
#    Leaves header + payload in ${WORK}, and sets VERSION and SECVER.
# ------------------------------------------------------------------------------
verify_image() {
  local image="$1" front="$SIG_SIZE" size want_size want_hash got_hash compatible product min
  [ -f "$image" ] || refuse "no such file: $image"

  # Admin config selects the only allowed format (never trust the image to pick)
  if [ -e "$ROOT_CA" ]; then   # firmware.pub is then ignored, or the old key would stay trusted
    front="$X509_BLOCK"
    [ "$(head -c ${#X509_MAGIC} "$image" | tr -d '\0')" = "$X509_MAGIC" ] || refuse "image is not signed with a certificate"
  else
    [ -s "$PUBKEY" ] || refuse "no trusted public key at $PUBKEY"
  fi

  size="$(stat -c %s "$image")"
  [ "$size" -gt $((front + HEADER_SIZE)) ] || refuse "file is too short to be a firmware image"
  tail -c +$((front + 1)) "$image" | head -c "$HEADER_SIZE" > "${WORK}/header" || true   # head closes the pipe early

  # 4a. Authentic: verify signature BEFORE parsing header or unpacking payload
  if [ -e "$ROOT_CA" ]; then
    verify_certificates "$image"
  else
    head -c "$SIG_SIZE" "$image" > "${WORK}/sig"
    openssl pkeyutl -verify -pubin -inkey "$PUBKEY" -rawin -in "${WORK}/header" -sigfile "${WORK}/sig" >/dev/null 2>&1 \
      || refuse "signature is not valid for the trusted key"
    SIGNED_BY="key  $(openssl pkey -pubin -in "$PUBKEY" -outform DER | sha256sum | cut -c1-16)"
  fi

  # 4b. Complete: exact file size and SHA-256 match the signed header (no extra bytes allowed)
  [ "$(field format '^[a-z0-9-]+$')" = "mission-control-fw-v1" ] || refuse "unknown image format"
  want_size="$(field payload_size '^[0-9]{1,10}$')"
  [ "$size" -eq $((front + HEADER_SIZE + want_size)) ] || refuse "file size does not match the signed header"
  tail -c +$((front + HEADER_SIZE + 1)) "$image" > "${WORK}/payload"
  want_hash="$(field payload_sha256 '^[0-9a-f]{64}$')"
  got_hash="$(sha256sum "${WORK}/payload" | cut -d' ' -f1)"
  [ "$got_hash" = "$want_hash" ] || refuse "payload hash does not match the signed header"

  # 4c. Meant for this device?
  product="$(field product '^[a-z0-9-]+$')"
  [ "$product" = "$PRODUCT" ] || refuse "image is for product '$product'"
  compatible="$(field compatible '^[a-z0-9,.-]+$')"
  [ -r "$DT" ] || refuse "cannot read the board name from $DT"
  tr '\0' '\n' < "$DT" > "${WORK}/board"
  grep -Fxq -- "$compatible" "${WORK}/board" || refuse "image is for board '$compatible', this is '$(head -1 "${WORK}/board")'"

  # 4d. Anti-rollback: reject validly signed images older than our last security fix
  VERSION="$(field version '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')"
  SECVER="$(field security_version '^[0-9]{1,9}$')"
  min="$(min_security_version)"
  [ "$((10#$SECVER))" -ge "$((10#$min))" ] || refuse "rollback: image has security version $SECVER, this device needs $min or higher"

  echo "VERIFIED: $VERSION for $compatible, security version $SECVER (device minimum $min)"
  echo "          payload sha256 $got_hash"
  echo "          signed by $SIGNED_BY"
}

# ------------------------------------------------------------------------------
# 5. Install verified image (stage -> verify -> self-test -> atomic swap -> bump counter)
# ------------------------------------------------------------------------------
install_image() {
  local release
  umask 022
  mkdir -p "$ROOT/releases" "$STATE"

  # Copy first, then verify the copy: prevents a TOCTOU swap if the source lives in a shared folder
  WORK="$(mktemp -d "$ROOT/.staging.XXXXXX")"
  if [ "$1" = - ]; then head -c "$MAX_STDIN" > "${WORK}/image"; else cp -- "$1" "${WORK}/image"; fi
  verify_image "${WORK}/image"

  # Extract and run the self-test on the real Pi hardware before touching the active release
  mkdir "${WORK}/root"
  tar -xzf "${WORK}/payload" -C "${WORK}/root" --no-same-owner
  "${WORK}/root/bin/sensor-selftest" || refuse "self-test failed on this device; nothing was changed"
  echo "--> Self-test passed on $(uname -m)"

  release="$ROOT/releases/$VERSION"
  chmod 755 "${WORK}/root"
  cp "${WORK}/header" "${WORK}/root/HEADER"

  # Re-installing the same version: move the old copy aside so "current" is swapped cleanly
  if [ -e "$release" ]; then mv "$release" "${WORK}/old"; fi
  mv "${WORK}/root" "$release"
  ln -s "releases/$VERSION" "${WORK}/current"
  mv -T "${WORK}/current" "$ROOT/current"            # atomic: "current" is the old release or the new one

  # Raise the rollback counter last, so a failed install cannot lock out the working release
  printf '%s\n' "$((10#$SECVER))" > "$STATE/security_version.new"
  mv "$STATE/security_version.new" "$STATE/security_version"
  sync
  echo "INSTALLED: $VERSION -> $ROOT/current"
}

# ------------------------------------------------------------------------------
# 6. CLI entry point
# ------------------------------------------------------------------------------
case "${1:-}" in
  verify)  [ $# -eq 2 ] || { echo "usage: $0 verify <image>" >&2; exit 2; }
           WORK="$(mktemp -d)"; verify_image "$2" ;;
  install) [ $# -eq 2 ] || { echo "usage: $0 install <image or ->" >&2; exit 2; }
           if [ "$(id -u)" -ne 0 ] && [ -z "${FW_ROOT:-}" ]; then echo "install needs root" >&2; exit 2; fi
           install_image "$2" ;;
  status)  echo "installed: $(readlink "$ROOT/current" 2>/dev/null || echo none)"
           echo "minimum security version: $(min_security_version)" ;;
  *)       echo "usage: $0 verify <image> | install <image> | status" >&2; exit 2 ;;
esac