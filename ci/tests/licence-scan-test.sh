#!/usr/bin/env bash
# Local test for ci/scripts/scan/licence-scan.sh on a throwaway copy of the repo (MCO-63).
#   NUGET_PACKAGES_SRC=~/.nuget/packages ci/tests/licence-scan-test.sh      (trivy binary on PATH)
#   LICENCE_SCAN_RUNNER=docker NUGET_PACKAGES_SRC=... ci/tests/licence-scan-test.sh   (pinned image)
# NUGET_PACKAGES_SRC: a restored packages folder for this repo (run 'dotnet restore' first).
# No network needed: licence scanning uses no vulnerability DB.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
: "${NUGET_PACKAGES_SRC:?set NUGET_PACKAGES_SRC to a restored NuGet packages folder}"
export LICENCE_SCAN_RUNNER="${LICENCE_SCAN_RUNNER:-local}"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

( cd "${ROOT}" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "${WORK}" )
cd "${WORK}"
scan() { ci/scripts/scan/licence-scan.sh >/dev/null 2>&1; }
findings() {   # findings: "<licence>:<severity>:<lock file>" per finding in the DefectDojo report
  python3 -I -c 'import json,sys
for r in json.load(open(sys.argv[1])).get("Results") or []:
    for l in r.get("Licenses") or []: print("%s:%s:%s" % (l["Name"], l["Severity"], r["Target"]))' licence-scan/licence-findings.json
}
gate_has() { grep -q -- "$1" licence-scan/licence-gate.txt; }

# 0. No restored packages: refuse (exit 2), never pass.
rc=0; scan || rc=$?
if [ "${rc}" -eq 2 ]; then pass "no packages folder: refused (exit 2)"
else fail "no packages folder: rc=${rc}"; fi

# 1. The real repo passes, every report is written, the hand-checked exception is used.
mkdir -p .nuget_packages && cp -R "${NUGET_PACKAGES_SRC}/." .nuget_packages/
if scan; then pass "repo passes"
else cat licence-scan/licence-gate.txt; fail "repo failed"; fi
for f in licence-full.json licence-findings.json licence-native.json licence-report.txt licence-gate.txt; do
  [ -s "licence-scan/${f}" ] || fail "report ${f} missing"
done
if grep -q "^xunit.abstractions .*exception, expires" licence-scan/licence-report.txt; then pass "reports written; licenseUrl-only package passes only through its exception"
else fail "exception not shown in report"; fi

# 1b. DefectDojo report (MCO-70): nothing for our MIT/Apache-2.0 packages; the gate still sees tests/.
[ -z "$(findings)" ] || fail "permissive licences in licence-findings.json: $(findings | head -3)"
grep -q "tests/MissionControl.Tests" licence-scan/licence-report.txt || fail "gate no longer covers tests/"
pass "DefectDojo report empty for permissive licences; the gate still covers tests/"

# 1c. The ignore list works on its own, not only through the severity filter (a misspelt key is
#     accepted by Trivy without a warning).
sed 's/^  - HIGH$/  - LOW/' ci/trivy-licence.yaml > low.yaml
LICENCE_FINDINGS_CONFIG=low.yaml scan || fail "scan with LOW severity"
if [ -z "$(findings)" ]; then pass "ignored licences stay out even with LOW enabled"
else fail "license.ignored has no effect"; fi

# 1d. C libraries (MCO-81): cJSON is on the report; a wrong or forbidden licence fails.
MF=src/native/third_party/dependencies.cdx.json
if grep -Eq "^cJSON +1\.7\.19 +MIT .* ok " licence-scan/licence-report.txt; then pass "cJSON checked: MIT in the manifest and in its files"
else fail "cJSON not in the report"; fi
cp "${MF}" keep.json
sed -i 's/"id": "MIT"/"id": "GPL-3.0-only"/' "${MF}"
if scan; then fail "C library with GPL-3.0-only passed"; fi
if gate_has "not in allow list: cJSON"; then pass "C library declared GPL-3.0-only fails"; else fail "C library GPL message"; fi
sed 's/"id": "MIT"/"id": "Apache-2.0"/' keep.json > "${MF}"
if scan; then fail "wrong declared licence passed"; fi
if gate_has "manifest says Apache-2.0, the source files say MIT"; then pass "allowed but wrong licence in the manifest fails"
else fail "licence mismatch message"; fi
cp keep.json "${MF}"

# 2. Expired exception: fails.
if LICENCE_GATE_TODAY=2099-01-01 scan; then fail "expired exception passed"; fi
if gate_has "exception expired"; then pass "expired exception fails the gate"
else fail "expired exception message"; fi

# 3. Same package without the exception: UNKNOWN fails (Trivy alone reports nothing for it).
python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1])); p["exceptions"]=[]; json.dump(p,open(sys.argv[2],"w"))' \
  ci/licence-policy.json no-exc.json
if LICENCE_POLICY=no-exc.json scan; then fail "UNKNOWN licence passed"; fi
if gate_has "UNKNOWN.*xunit.abstractions"; then pass "package with no SPDX licence fails as UNKNOWN"
else fail "UNKNOWN message"; fi

# Planted packages: a lock file + .nuspec per case. Copyleft and expressions.
plant() {   # plant <id> <version> <spdx-expression>
  local id="$1" ver="$2" lic="$3" l; l="$(echo "$1" | tr '[:upper:]' '[:lower:]')"
  mkdir -p ".nuget_packages/${l}/${ver}"
  cat > ".nuget_packages/${l}/${ver}/${l}.nuspec" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd">
  <metadata><id>${id}</id><version>${ver}</version><authors>test</authors>
    <license type="expression">${lic}</license><description>test</description></metadata>
</package>
EOF
  mkdir -p planted
  cat > planted/packages.lock.json <<EOF
{ "version": 1, "dependencies": { "net10.0": {
  "${id}": { "type": "Direct", "requested": "[${ver}, )", "resolved": "${ver}", "contentHash": "x" } } } }
EOF
}
plant Planted.Gpl 1.0.0 "GPL-3.0-only"
if scan; then fail "GPL-3.0-only passed"; fi
if gate_has "not in allow list: Planted.Gpl"; then pass "GPL-3.0-only dependency fails the gate"
else fail "GPL message"; fi
if [ "$(findings)" = "GPL-3.0-only:HIGH:planted/packages.lock.json" ]; then pass "GPL-3.0-only is the one HIGH finding for DefectDojo, although the gate failed"
else fail "GPL finding: $(findings)"; fi
mv planted tests/planted
if scan; then fail "GPL-3.0-only under tests/ passed the gate"; fi
if [ -z "$(findings)" ]; then pass "same package under tests/: gate fails, nothing sent to DefectDojo"
else fail "tests/ not skipped"; fi
mv tests/planted planted

plant Planted.Dual 1.0.0 "MIT OR GPL-3.0-only"
if scan; then pass "'MIT OR GPL-3.0-only' passes (we may choose MIT)"
else fail "OR expression failed"; fi

plant Planted.Both 1.0.0 "MIT AND LGPL-2.1-only"
if scan; then fail "'MIT AND LGPL-2.1-only' passed"; fi
if gate_has "Planted.Both"; then pass "'MIT AND LGPL-2.1-only' fails (both apply)"
else fail "AND message"; fi

# 4. No lock files at all: fail closed.
rm -rf planted; find . -name packages.lock.json -not -path './.nuget_packages/*' -delete
if scan; then fail "no lock files passed"; fi
if gate_has "no NuGet packages found"; then pass "no lock files: fails closed"
else fail "empty message"; fi
echo "ALL CHECKS PASSED"
