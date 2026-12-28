#!/usr/bin/env bash
# Layout of a firmware image signed with a certificate (MCO-97). Sourced by the signing script and the tamper
# test. infra/firmware/fw-update.sh repeats these numbers, because it must work alone on the Pi.
#
#   offset 0      512  magic line, zero padded
#   offset 512    512  slot: signature of the header (ECDSA P-256, SHA-256)
#   offset 1024  4096  slot: build certificate (DER)
#   offset 5120  4096  slot: intermediate certificate (DER)
#   offset 9216 16384  slot: RFC 3161 timestamp response over the signature
#   offset 25600 1024  header, then the payload: the same two parts as in the older format
# A slot is 8 digits with the length of its content, the content, then zero bytes.
# shellcheck disable=SC2034  # used by the scripts that source this file
FW2_MAGIC="MCFW-X509-V2"
FW2_BLOCK=25600

fw2_slot() {   # fw2_slot <file> <slot size>
  local n; n="$(stat -c %s "$1")"
  if [ "$n" -eq 0 ] || [ "$n" -gt $(( $2 - 8 )) ]; then echo "$1 ($n bytes) does not fit its slot of $2" >&2; return 1; fi
  printf '%08d' "$n"; cat "$1"; head -c $(( $2 - 8 - n )) /dev/zero
}

fw2_pack() {   # fw2_pack <signature> <leaf.der> <intermediate.der> <timestamp> <header> <payload> <out image>
  { printf '%s\n' "${FW2_MAGIC}"; head -c $(( 512 - ${#FW2_MAGIC} - 1 )) /dev/zero
    fw2_slot "$1" 512 && fw2_slot "$2" 4096 && fw2_slot "$3" 4096 && fw2_slot "$4" 16384 && cat "$5" "$6"
  } > "$7"
}

is_fw2() { [ "$(head -c "${#FW2_MAGIC}" "$1" | tr -d '\0')" = "${FW2_MAGIC}" ]; }
is_certificate() { grep -q -- '-----BEGIN CERTIFICATE-----' "$1"; }   # else a plain public key
