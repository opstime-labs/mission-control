#!/usr/bin/env bash
# Negative tests for verify-release-provenance.sh (MCO-55). Each tampered input MUST be refused:
#   a) one byte flipped in the tarball          (provenance subject digest no longer matches)
#   b) SBOM edited (a component removed)        (SBOM digest no longer matches the byproduct)
#   c) provenance edited (builder digest swap)  (signature no longer verifies)
#   d) valid provenance for ANOTHER file name   (subject name binding)
# Usage: tamper-test-provenance.sh <tarball> <sbom> <provenance> <provenance.sig> <pubkey> [expected_name]
set -euo pipefail
TARBALL="${1:?}"; SBOM="${2:?}"; PROV="${3:?}"; SIG="${4:?}"; PUB="${5:?}"; NAME="${6:-$(basename "${TARBALL}")}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

must_refuse() {  # must_refuse <label> <tarball> <sbom> <provenance> <expected_name>
  if "${DIR}/verify/verify-release-provenance.sh" "$2" "$3" "$4" "${SIG}" "${PUB}" "$5" >/dev/null 2>&1; then
    echo "TAMPER TEST FAILED (${1}): tampered input was accepted" >&2; exit 1
  fi
  echo "TAMPER TEST PASSED (${1}): refused"
}

cp "${TARBALL}" "${WORK}/t.tar.gz"
BYTE=$(od -An -tu1 -N1 "${TARBALL}" | tr -d ' ')
printf '%b' "\\0$(printf '%03o' $(( BYTE ^ 255 )))" | dd of="${WORK}/t.tar.gz" bs=1 seek=0 count=1 conv=notrunc 2>/dev/null
cmp -s "${TARBALL}" "${WORK}/t.tar.gz" && { echo "TAMPER TEST BROKEN: copy not modified" >&2; exit 2; }
must_refuse "tarball modified" "${WORK}/t.tar.gz" "${SBOM}" "${PROV}" "${NAME}"

python3 -I -c 'import json,sys; b=json.load(open(sys.argv[1])); b["components"]=b["components"][1:]; json.dump(b,open(sys.argv[2],"w"))' \
  "${SBOM}" "${WORK}/sbom.json"
must_refuse "SBOM edited" "${TARBALL}" "${WORK}/sbom.json" "${PROV}" "${NAME}"

python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1]))
for d in p["predicate"]["buildDefinition"]["resolvedDependencies"]:
    if d.get("name")=="builder-image": d["digest"]["sha256"]="0"*64
json.dump(p,open(sys.argv[2],"w"),indent=2,sort_keys=True)' "${PROV}" "${WORK}/prov.json"
must_refuse "provenance edited" "${TARBALL}" "${SBOM}" "${WORK}/prov.json" "${NAME}"

must_refuse "wrong file name" "${TARBALL}" "${SBOM}" "${PROV}" "other-release.tar.gz"
