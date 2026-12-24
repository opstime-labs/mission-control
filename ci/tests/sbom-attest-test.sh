#!/usr/bin/env bash
# Local end-to-end test for sbom-image.sh -> attest-sbom.sh -> verify-sbom.sh.
# Uses a throwaway local registry (crane registry serve), a throwaway cosign key pair and a
# 2-platform test image (alpine + a fake app/libsensor_hal.so). No Vault, no Nexus.
#
#   ci/tests/sbom-attest-test.sh        needs trivy, cosign, crane, python3 on PATH; network
#                                       once, to pull alpine:3.22 for the test image
# What this does NOT cover: the docker runners and the Vault key (hashivault://cosign). The
# Vault signing path itself is covered by vault-cosign-image-test.sh.
set -euo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)"
export SBOM_RUNNER=local COSIGN_RUNNER=local TRIVY_INSECURE=true COSIGN_PASSWORD=""
WORK="$(mktemp -d)"; PORT="${TEST_REGISTRY_PORT:-5555}"; REG="localhost:${PORT}"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
crane registry serve --address "${REG}" >"${WORK}/registry.log" 2>&1 &
REG_PID=$!
trap 'kill "${REG_PID}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT
sleep 1
cd "${WORK}"

# Test image: alpine (real OS packages for Trivy) + app/libsensor_hal.so, for amd64 and arm64.
mkdir -p layer/app && head -c 4096 /dev/urandom > layer/app/libsensor_hal.so
tar -C layer -cf native.tar app
WANT_SHA="$(sha256sum layer/app/libsensor_hal.so | cut -d' ' -f1)"
for arch in amd64 arm64; do
  crane append -b alpine:3.22 --platform "linux/${arch}" -f native.tar -t "${REG}/t/app:${arch}" >/dev/null 2>&1
  crane append -b alpine:3.22 --platform "linux/${arch}" -f /dev/null -t "${REG}/t/nolib:${arch}" >/dev/null 2>&1 || true
done
crane index append -m "${REG}/t/app:amd64" -m "${REG}/t/app:arm64" -t "${REG}/t/app:multi" >/dev/null 2>&1
REF="${REG}/t/app@$(crane digest "${REG}/t/app:multi")"
NOLIB="${REG}/t/nolib@$(crane digest "${REG}/t/nolib:amd64")"

# 1. SBOM per platform, with the native library and its real hash.
"${S}/sbom/sbom-image.sh" "${REF}" >/dev/null 2>&1 || fail "sbom-image.sh failed"
for p in linux-amd64 linux-arm64; do
  f="sbom/sbom-${p}.cdx.json"
  python3 -I - "${f}" "${WANT_SHA}" <<'PY' || fail "SBOM content (${p})"
import json, sys
bom = json.load(open(sys.argv[1]))
names = [c["name"] for c in bom["components"]]
native = [c for c in bom["components"] if c["name"] == "sensor_hal"][0]
assert native["hashes"][0]["content"] == sys.argv[2], "hash mismatch"
assert "musl" in names, "OS packages missing"
libc = [c["bom-ref"] for c in bom["components"] if c["name"] == "musl"][0]
edge = [d for d in bom["dependencies"] if d["ref"] == native["bom-ref"]]
cjson = [c for c in bom["components"] if c["name"] == "cJSON"][0]
assert cjson["purl"] == "pkg:github/davegamble/cjson@v1.7.19" and cjson["cpe"] and cjson["licenses"], "cJSON identifiers"
assert edge and edge[0]["dependsOn"] == [cjson["bom-ref"], libc], "sensor_hal -> cJSON and C library edges missing"
PY
done
pass "SBOM per platform: OS packages + libsensor_hal.so (hash of the file in the image, edge to the C library)"

# 2. An image without the library: no SBOM (the script must not record a component it can't see).
if "${S}/sbom/sbom-image.sh" "${NOLIB}" linux/amd64 >/dev/null 2>&1; then fail "SBOM made without the .so"; fi
pass "image without libsensor_hal.so is refused"

cosign generate-key-pair --output-key-prefix good >/dev/null 2>&1
cosign generate-key-pair --output-key-prefix other >/dev/null 2>&1

# 3. Before attesting: deploy gate refuses.
if "${S}/verify/verify-sbom.sh" "${REF}" good.pub >/dev/null 2>&1; then fail "verified with no attestation"; fi
pass "no attestation -> verify fails closed"

# 4. Only one platform attested: still refused.
COSIGN_KEY=good.key "${S}/sbom/attest-sbom.sh" "${REF}" sbom/sbom-linux-amd64.cdx.json >/dev/null 2>&1 \
  || fail "attest (amd64) failed"
if "${S}/verify/verify-sbom.sh" "${REF}" good.pub >/dev/null 2>&1; then fail "verified with arm64 missing"; fi
pass "one platform missing -> verify fails"

# 5. Both attested: passes, verified SBOMs written out.
COSIGN_KEY=good.key "${S}/sbom/attest-sbom.sh" "${REF}" sbom/sbom-linux-arm64.cdx.json >/dev/null 2>&1 \
  || fail "attest (arm64) failed"
SBOM_OUT_DIR=verified "${S}/verify/verify-sbom.sh" "${REF}" good.pub >/dev/null 2>&1 || fail "verify failed"
[ -s verified/sbom-linux-amd64.verified.cdx.json ] && [ -s verified/sbom-linux-arm64.verified.cdx.json ] \
  || fail "verified SBOMs not written"
pass "both platforms attested with the pinned key -> verify passes"

# 6. Another key: refused.
if "${S}/verify/verify-sbom.sh" "${REF}" other.pub >/dev/null 2>&1; then fail "other key verified"; fi
pass "a different public key is refused"

# 7. Image without our native library (the builder image): SBOM_NATIVE_PATH=none.
SBOM_DIR=sbom-nolib SBOM_NATIVE_PATH=none "${S}/sbom/sbom-image.sh" "${NOLIB}" linux/amd64 >/dev/null 2>&1 \
  || fail "SBOM without native lib failed"
COSIGN_KEY=good.key "${S}/sbom/attest-sbom.sh" "${NOLIB}" sbom-nolib/sbom-linux-amd64.cdx.json >/dev/null 2>&1 \
  || fail "attest (nolib) failed"
SBOM_PLATFORMS=linux/amd64 SBOM_REQUIRE_NATIVE=false "${S}/verify/verify-sbom.sh" "${NOLIB}" good.pub >/dev/null 2>&1 \
  || fail "verify (nolib, native not required) failed"
if SBOM_PLATFORMS=linux/amd64 "${S}/verify/verify-sbom.sh" "${NOLIB}" good.pub >/dev/null 2>&1; then
  fail "nolib SBOM passed where the native lib is required"; fi
pass "image without native lib: SBOM + attest + verify with SBOM_REQUIRE_NATIVE=false; refused by default"

# 8. A signed SBOM that leaves out the third-party C code: refused (MCO-81).
python3 -I - sbom/sbom-linux-amd64.cdx.json nocjson.cdx.json <<'PY'
import json, sys
bom = json.load(open(sys.argv[1]))
ref = [c["bom-ref"] for c in bom["components"] if c["name"] == "cJSON"][0]
bom["components"] = [c for c in bom["components"] if c["name"] != "cJSON"]
for d in bom["dependencies"]:
    d["dependsOn"] = [r for r in d.get("dependsOn", []) if r != ref]
json.dump(bom, open(sys.argv[2], "w"))
PY
OLD="${REG}/t/app@$(crane digest "${REG}/t/app:amd64")"
COSIGN_KEY=good.key "${S}/sbom/attest-sbom.sh" "${OLD}" nocjson.cdx.json >/dev/null 2>&1 || fail "attest (no cJSON) failed"
if OUT="$(SBOM_PLATFORMS=linux/amd64 "${S}/verify/verify-sbom.sh" "${OLD}" good.pub 2>&1)"; then fail "SBOM without cJSON verified"; fi
[[ "${OUT}" == *"does not list third-party C code"*"cJSON 1.7.19"* ]] || fail "SBOM without cJSON: wrong reason: ${OUT}"
pass "signed SBOM without the third-party C library is refused"
echo "ALL CHECKS PASSED"
