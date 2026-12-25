#!/usr/bin/env bash
# Local test for the signed firmware image (MCO-80). Needs Docker and openssl 3. No Vault: a throwaway
# Ed25519 key signs here; ci/tests/vault-gitlab-jwt-test.sh covers the Vault side.
#   ci/tests/firmware-image-test.sh
# 1. cross-compile + pack, twice: same bytes. 2. tamper tests, SBOM checks. 3. board and rollback checks.
# 4. install on Debian 12 arm64 under QEMU emulation (skipped with a warning if arm64 cannot run here;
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

if [ "$(docker run --rm --platform linux/arm64 "${PI_IMAGE}" uname -m 2>/dev/null)" != aarch64 ]; then
  echo "WARNING: arm64 containers do not run here; the install test was SKIPPED" >&2
  echo "CHECKS PASSED, install test skipped"; exit 0
fi
cp "$FW" "${WORK}/fw.pub" "${WORK}/dt" "${WORK}/pi/"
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
[ -z "$(ls -d /opt/mission-control-fw/.staging.* 2>/dev/null)" ] || { echo "staging left behind"; exit 1; }
PI
docker run --rm --platform linux/arm64 --network none -v "${WORK}/pi:/pi:ro" "${PI_IMAGE}" bash /pi/run.sh || fail "install on arm64"
pass "install on Debian 12 arm64 (emulated): v1, then v2; downgrade and unsigned refused, v2 stays active"
echo "ALL CHECKS PASSED"
