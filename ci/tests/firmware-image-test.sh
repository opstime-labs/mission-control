#!/usr/bin/env bash
# Local test for the signed firmware image (MCO-80). Needs Docker and openssl 3. No Vault: a throwaway
# Ed25519 key signs here; ci/tests/vault-gitlab-jwt-test.sh covers the Vault side.
#   ci/tests/firmware-image-test.sh
# 1. cross-compile + pack, twice: same bytes. 2. tamper tests, SBOM checks. 3. board and rollback checks.
# 4. certificate format (MCO-97): tamper tests, and a device never trusts the old key and certificates together.
#    Throwaway certificates made with openssl; ci/tests/vault-firmware-pki-test.sh covers Vault.
# 5. install on Debian 12 arm64 under QEMU emulation (skipped with a warning if arm64 cannot run here;
#    enable it with the binfmt image from ci/tool-images.conf).
set -euo pipefail
cd "$(dirname "$0")/../.."
PI_IMAGE="${PI_IMAGE:-buildpack-deps:bookworm-curl}"   # Debian 12 with openssl
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
FW="${PWD}/infra/firmware/fw-update.sh"

build() {   # build <version> <security version> <out dir>
  sed "s/^FW_SECURITY_VERSION=.*/FW_SECURITY_VERSION=$2/" infra/firmware/firmware.conf > "${WORK}/conf"
  TARGET_RELEASE_TAG="$1" FW_CONF="${WORK}/conf" OUT_DIR="$3" ci/scripts/build/firmware-image.sh > "${WORK}/build.log" 2>&1 \
    || { cat "${WORK}/build.log" >&2; fail "build $1"; }
}
openssl genpkey -algorithm ed25519 -out "${WORK}/fw.key"
openssl pkey -in "${WORK}/fw.key" -pubout -out "${WORK}/fw.pub"
sign() {   # sign <base> <image>
  openssl pkeyutl -sign -inkey "${WORK}/fw.key" -rawin -in "$1.header" -out "$1.sig"
  cat "$1.sig" "$1.header" "$1.payload" > "$2"
}

export FW_REBUILD=1   # really compile twice: a cached result would prove nothing
build 1.0 1 "${WORK}/a"; build 1.0 1 "${WORK}/b"
for part in header payload img.cdx.json; do
  cmp "${WORK}/a/mission-control-fw-1.0.${part}" "${WORK}/b/mission-control-fw-1.0.${part}" || fail "two builds differ (${part})"
done
pass "compiled twice: same bytes"
grep -q "OK self-test passed under QEMU" "${WORK}/build.log" || fail "self-test did not run"
pass "aarch64 self-test ran under QEMU"
unset FW_REBUILD
build 2.0 2 "${WORK}/c"
mkdir "${WORK}/pi"
sign "${WORK}/a/mission-control-fw-1.0" "${WORK}/pi/v1.img"
sign "${WORK}/c/mission-control-fw-2.0" "${WORK}/pi/v2.img"
{ head -c 64 /dev/zero; cat "${WORK}/a/mission-control-fw-1.0.header" "${WORK}/a/mission-control-fw-1.0.payload"; } > "${WORK}/pi/unsigned.img"

SBOM="${WORK}/a/mission-control-fw-1.0.img.cdx.json"
ci/scripts/verify/verify-firmware-sbom.sh "${WORK}/pi/v1.img" "${SBOM}" "${WORK}/fw.pub"
ci/scripts/verify/tamper-test-firmware.sh "${WORK}/pi/v1.img" "${SBOM}" "${WORK}/fw.pub"

# A wrong SBOM must be refused even if it was signed: the header names it, but its content is not true.
sbom_refused() {   # sbom_refused <label> <python edit of bom> <expected reason>
  local out d="${WORK}/s"; rm -rf "$d"; mkdir "$d"
  cp "${WORK}/a/mission-control-fw-1.0.payload" "$d/x.payload"
  python3 -I -c 'import json,sys; bom=json.load(open(sys.argv[1])); exec(sys.argv[2]); json.dump(bom, open(sys.argv[3],"w"))' \
    "${SBOM}" "$2" "$d/x.cdx.json"
  sed "s/^sbom_sha256=.*/sbom_sha256=$(sha256sum "$d/x.cdx.json" | cut -d' ' -f1)/" \
    "${WORK}/a/mission-control-fw-1.0.header" > "$d/x.header"
  sign "$d/x" "$d/x.img"
  if out="$(ci/scripts/verify/verify-firmware-sbom.sh "$d/x.img" "$d/x.cdx.json" "${WORK}/fw.pub" 2>&1)"; then fail "$1 accepted"; fi
  if [[ "$out" == *"$3"* ]]; then pass "$1: ${out##*$'\n'}"; else fail "$1: wrong reason: $out"; fi
}
sbom_refused "signed SBOM without cJSON" 'bom["components"]=[c for c in bom["components"] if c["name"]!="cJSON"]' "does not list third-party C code"
sbom_refused "signed SBOM without the self-test" 'bom["components"]=[c for c in bom["components"] if c["name"]!="sensor-selftest"]' "bin/sensor-selftest is not in the SBOM"
sbom_refused "signed SBOM of another image" 'bom["metadata"]["component"]["hashes"][0]["content"]="0"*64' "describes another payload"
# the format before MCO-90: no such line, newline padded to 1024 bytes
{ grep -v '^sbom_sha256=' "${WORK}/a/mission-control-fw-1.0.header"; head -c 1024 /dev/zero | tr '\0' '\n'; } > "${WORK}/s/long"
head -c 1024 "${WORK}/s/long" > "${WORK}/s/x.header"
sign "${WORK}/s/x" "${WORK}/s/x.img"
if out="$(ci/scripts/verify/verify-firmware-sbom.sh "${WORK}/s/x.img" "${SBOM}" "${WORK}/fw.pub" 2>&1)"; then fail "image without an SBOM hash accepted"; fi
[[ "$out" == *"names no SBOM"* ]] || fail "image without an SBOM hash: wrong reason: $out"
pass "image without an SBOM hash refused"

export FW_PUBKEY="${WORK}/fw.pub" FW_STATE="${WORK}/state"; mkdir "${FW_STATE}"
refused() { local out; if out="$("$FW" verify "$2" 2>&1)"; then fail "$1 accepted"; fi
  if [[ "$out" == *"$3"* ]]; then pass "$1: $out"; else fail "$1: wrong reason: $out"; fi; }
printf 'raspberrypi,5-model-b\0brcm,bcm2712\0' > "${WORK}/dt"; export FW_DT_COMPATIBLE="${WORK}/dt"
refused "other board" "${WORK}/pi/v1.img" "this is 'raspberrypi,5-model-b'"
printf 'raspberrypi,400\0brcm,bcm2711\0' > "${WORK}/dt"
refused "unsigned" "${WORK}/pi/unsigned.img" "signature is not valid"
echo 2 > "${FW_STATE}/security_version"
refused "older signed image" "${WORK}/pi/v1.img" "rollback"
echo garbage > "${FW_STATE}/security_version"
refused "unreadable counter" "${WORK}/pi/v1.img" "rollback counter is unreadable"

echo 0 > "${FW_STATE}/security_version"
C="${WORK}/ca"; mkdir "$C"
ec() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1" 2>/dev/null; }
FIRMWARE_ROOT_PASS_FILE="${WORK}/pass"; export FIRMWARE_ROOT_PASS_FILE; openssl rand -hex 16 > "${WORK}/pass"
infra/vault/firmware-root.sh create "$C/root" >/dev/null
ec "$C/int.key"; openssl req -new -key "$C/int.key" -subj "/CN=Test signing CA" -out "$C/int.csr"
infra/vault/firmware-root.sh sign "$C/root" "$C/int.csr" "$C/int.crt" >/dev/null 2>&1
ec "$C/leaf.key"; openssl req -new -key "$C/leaf.key" -subj "/CN=mission-control-firmware" -out "$C/leaf.csr"
printf 'keyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$C/ext"
openssl x509 -req -in "$C/leaf.csr" -CA "$C/int.crt" -CAkey "$C/int.key" -set_serial 7 -days 1 -extfile "$C/ext" -out "$C/leaf.crt" 2>/dev/null
openssl x509 -in "$C/int.crt" -outform DER -out "$C/int.der"; openssl x509 -in "$C/leaf.crt" -outform DER -out "$C/leaf.der"
python3 ci/tests/lib/test-tsa.py init "$C/tsa"; export FIRMWARE_TSA_ROOT="$C/tsa/root.crt"
# shellcheck source=../scripts/lib/firmware-x509.sh
. ci/scripts/lib/firmware-x509.sh
sign_x509() {   # sign_x509 <base> <image>
  openssl dgst -sha256 -sign "$C/leaf.key" -out "$C/sig" "$1.header"
  python3 ci/tests/lib/test-tsa.py stamp "$C/tsa" "$C/sig" "$C/ts"
  fw2_pack "$C/sig" "$C/leaf.der" "$C/int.der" "$C/ts" "$1.header" "$1.payload" "$2"
}
sign_x509 "${WORK}/a/mission-control-fw-1.0" "${WORK}/pi/x1.img"
sign_x509 "${WORK}/c/mission-control-fw-2.0" "${WORK}/pi/x2.img"
ci/scripts/verify/verify-firmware-sbom.sh "${WORK}/pi/x1.img" "${SBOM}" "$C/root/root.crt"
ci/scripts/verify/tamper-test-firmware.sh "${WORK}/pi/x1.img" "${SBOM}" "$C/root/root.crt"
FW_ROOT_CA="${WORK}/absent" refused "certificate image on a device that only has the old key" "${WORK}/pi/x1.img" "signature is not valid for the trusted key"
export FW_ROOT_CA="$C/root/root.crt" FW_TSA_ROOT="$C/tsa/root.crt"   # FW_PUBKEY is still set, on purpose
refused "old key image on a device with the root installed" "${WORK}/pi/v1.img" "not signed with a certificate"
FW_TSA_ROOT="${WORK}/absent" refused "no timestamp root installed" "${WORK}/pi/x1.img" "no trusted timestamp root"
FW_TSA_ROOT="$C/root/root.crt" refused "timestamp from an unknown server" "${WORK}/pi/x1.img" "timestamp is not valid"
infra/vault/firmware-root.sh create "$C/root2" >/dev/null
FW_ROOT_CA="$C/root2/root.crt" refused "chain to another root with the same name" "${WORK}/pi/x1.img" "certificate chain is not valid"
python3 - "${WORK}/pi/x1.img" "${WORK}/slot.img" <<'PY'
import sys
b = bytearray(open(sys.argv[1], "rb").read()); b[1024:1032] = b"99999999"; open(sys.argv[2], "wb").write(b)
PY
refused "a slot length that points outside" "${WORK}/slot.img" "signature block is damaged"
"$FW" verify "${WORK}/pi/x1.img" || fail "valid certificate image refused"
pass "certificate image accepted"
unset FW_ROOT_CA FW_TSA_ROOT

if [ "$(docker run --rm --platform linux/arm64 "${PI_IMAGE}" uname -m 2>/dev/null)" != aarch64 ]; then
  echo "WARNING: arm64 containers do not run here; the install test was SKIPPED" >&2
  echo "CHECKS PASSED, install test skipped"; exit 0
fi
cp "$FW" infra/firmware/sudoers "${WORK}/fw.pub" "${WORK}/dt" "${WORK}/pi/"; cp "$C/root/root.crt" "${WORK}/pi/root-ca.crt"; cp "$C/tsa/root.crt" "${WORK}/pi/timestamp-root.crt"
cat > "${WORK}/pi/run.sh" <<'PI'
set -euo pipefail
mkdir -p /etc/mission-control-fw; cp /pi/fw.pub /etc/mission-control-fw/firmware.pub
export FW_DT_COMPATIBLE=/pi/dt
bash /pi/fw-update.sh install /pi/v1.img
bash /pi/fw-update.sh install /pi/v2.img
if bash /pi/fw-update.sh install /pi/v1.img; then echo "downgrade accepted"; exit 1; fi
if bash /pi/fw-update.sh install /pi/unsigned.img; then echo "unsigned accepted"; exit 1; fi
bash /pi/fw-update.sh status
[ "$(readlink /opt/mission-control-fw/current)" = releases/2.0 ]
/opt/mission-control-fw/current/bin/sensor-selftest
# the switch to certificates (MCO-97): from here on only certificates count, although firmware.pub is still there
cp /pi/root-ca.crt /pi/timestamp-root.crt /etc/mission-control-fw/
if bash /pi/fw-update.sh install /pi/v2.img; then echo "old key accepted after the switch"; exit 1; fi
if bash /pi/fw-update.sh install /pi/x1.img; then echo "downgrade accepted"; exit 1; fi
bash /pi/fw-update.sh install /pi/x2.img
# as the CI does it (MCO-98): deployer, through the one sudo rule, image on stdin. x2 is installed again.
unset FW_DT_COMPATIBLE   # sudo drops it, so this copy of the script gets the test board as its default
useradd deployer
install -D -m 755 /pi/fw-update.sh /opt/mission-control-fw/bin/fw-update.sh
sed -i 's|/proc/device-tree/compatible|/pi/dt|' /opt/mission-control-fw/bin/fw-update.sh
install -m 440 /pi/sudoers /etc/sudoers.d/mission-control-fw; visudo -cq
as_ci() { runuser -u deployer -- sudo -n "$@"; }
FW=/opt/mission-control-fw/bin/fw-update.sh
rm /opt/mission-control-fw/current/bin/sensor-selftest   # damaged: installing again repairs it
as_ci "$FW" install - < /pi/x2.img
/opt/mission-control-fw/current/bin/sensor-selftest
if out="$(head -c 30000 /pi/x2.img | as_ci "$FW" install - 2>&1)"; then echo "cut-off image accepted"; exit 1; fi
[[ "$out" == *"file size does not match"* ]] || { echo "cut-off image: wrong reason: $out"; exit 1; }
if out="$(as_ci "$FW" install - < /pi/v2.img 2>&1)"; then echo "old key accepted"; exit 1; fi
[[ "$out" == *"not signed with a certificate"* ]] || { echo "old key: wrong reason: $out"; exit 1; }
for args in "install /pi/x2.img" "install - x" "status"; do
  # shellcheck disable=SC2086
  if out="$(as_ci "$FW" $args 2>&1)"; then echo "sudo allows: $args"; exit 1; fi
  [[ "$out" == *"password is required"* ]] || { echo "sudo, $args: wrong reason: $out"; exit 1; }
done
if as_ci FW_ROOT_CA=/pi/fw.pub "$FW" install - < /pi/x2.img; then echo "sudo lets the caller choose the root"; exit 1; fi
if as_ci id; then echo "sudo allows other commands"; exit 1; fi
[ "$(readlink /opt/mission-control-fw/current)" = releases/2.0 ]
[ -z "$(ls -d /opt/mission-control-fw/.staging.* 2>/dev/null)" ] || { echo "staging left behind"; exit 1; }
PI
docker build -q --platform linux/arm64 -t mc-fw-pi-test - >/dev/null <<EOF || fail "test image with sudo"
FROM ${PI_IMAGE}
RUN command -v sudo || { apt-get update -q && apt-get install -qy --no-install-recommends sudo; }
EOF
docker run --rm --platform linux/arm64 --network none -v "${WORK}/pi:/pi:ro" mc-fw-pi-test bash /pi/run.sh || fail "install on arm64"
pass "install on Debian 12 arm64 (emulated): v1, then v2; downgrade and unsigned refused, v2 stays active; then the switch to certificates"
pass "install as deployer: only through 'install -', a cut-off or old-key image refused, no other command or setting allowed"
echo "ALL CHECKS PASSED"
