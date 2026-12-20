#!/usr/bin/env bash
# Local test for the raw release SBOM + signed provenance (MCO-55). Needs trivy, openssl, python3.
# Uses a throwaway Ed25519 key in place of Vault's release-blob key (same raw-signature format).
#   1. sbom-raw.sh lists the NuGet package from deps.json and adds sensor_hal with its SHA-256
#   2. make_provenance.py refuses a builder image pinned by tag only
#   3. a signed provenance verifies (subject, SBOM digest, commit, builder digest)
#   4. tamper-test-provenance.sh: tarball, SBOM, provenance edits and a wrong name are all refused
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S="${ROOT}/ci/scripts"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
cd "${WORK}"

mkdir publish_raw
cat > publish_raw/MissionControl.Api.deps.json <<'JSON'
{"runtimeTarget":{"name":".NETCoreApp,Version=v10.0","signature":""},"compilationOptions":{},
 "targets":{".NETCoreApp,Version=v10.0":{"MissionControl.Api/1.0.0":{"dependencies":{"Serilog":"4.0.0"},"runtime":{"MissionControl.Api.dll":{}}},
  "Serilog/4.0.0":{"runtime":{"lib/net8.0/Serilog.dll":{}}}}},
 "libraries":{"MissionControl.Api/1.0.0":{"type":"project","serviceable":false,"sha512":""},
  "Serilog/4.0.0":{"type":"package","serviceable":true,"sha512":"sha512-x","path":"serilog/4.0.0","hashPath":"serilog.4.0.0.nupkg.sha512"}}}
JSON
printf 'not really an ELF, just bytes to hash\n' > publish_raw/libsensor_hal.so
NAME="mission-control-api-1-abc.tar.gz"
tar -czf "${NAME}" -C publish_raw .

SBOM_RUNNER=local GIT_COMMIT=abc123 "${S}/sbom/sbom-raw.sh" publish_raw "${NAME}.cdx.json" >/dev/null
python3 -I - "${NAME}.cdx.json" "$(sha256sum publish_raw/libsensor_hal.so | cut -d' ' -f1)" <<'PY' || fail "SBOM content"
import json, sys
b = json.load(open(sys.argv[1]))
names = {c["name"]: c for c in b["components"]}
assert "Serilog" in names, "NuGet package missing"
hal = names["sensor_hal"]
assert hal["hashes"][0]["content"] == sys.argv[2], "sensor_hal hash"
assert any(p["name"] == "mission-control:links" for p in hal["properties"]), "host libc property"
PY
pass "SBOM lists Serilog (deps.json) and sensor_hal with the file's SHA-256"

export CI_TOOL=local REPO_URL=https://example.invalid/repo RUN_URL=local:1 GIT_REF=main \
       GIT_COMMIT=0123456789abcdef0123456789abcdef01234567
if DOTNET_BUILDER_IMAGE=nexus:8082/x/builder:r4 python3 -I "${S}/lib/make_provenance.py" "${NAME}" "${NAME}.cdx.json" p.json 2>/dev/null; then
  fail "tag-only builder accepted"; fi
pass "provenance refuses a builder image pinned by tag only"

DOTNET_BUILDER_IMAGE="nexus.homelab.local:8082/infrastructure/dotnet-builder:r4@sha256:$(printf 'b%.0s' {1..64})"
export DOTNET_BUILDER_IMAGE
python3 -I "${S}/lib/make_provenance.py" "${NAME}" "${NAME}.cdx.json" "${NAME}.provenance.json"
openssl genpkey -algorithm ed25519 -out k.pem 2>/dev/null
openssl pkey -in k.pem -pubout -out k.pub
openssl pkeyutl -sign -inkey k.pem -rawin -in "${NAME}.provenance.json" -out "${NAME}.provenance.json.sig"
OUT=$("${S}/verify/verify-release-provenance.sh" "${NAME}" "${NAME}.cdx.json" "${NAME}.provenance.json" "${NAME}.provenance.json.sig" k.pub) \
  || fail "valid provenance refused"
grep -q "builder sha256:bbbbbbbbbbbb" <<<"${OUT}" || fail "builder digest not reported"
pass "signed provenance verifies: ${OUT#PROVENANCE VERIFIED: }"

"${S}/verify/tamper-test-provenance.sh" "${NAME}" "${NAME}.cdx.json" "${NAME}.provenance.json" "${NAME}.provenance.json.sig" k.pub \
  || fail "a tampered input was accepted"
pass "tarball, SBOM and provenance tampering and a wrong file name are all refused"
echo "ALL CHECKS PASSED"
