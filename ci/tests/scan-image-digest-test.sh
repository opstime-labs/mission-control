#!/usr/bin/env bash
# Local test for ci/scripts/scan/scan-image-digest.sh against a throwaway, authenticated, plain-HTTP
# registry (mimics homelab Nexus :8082). Needs docker + network to Docker Hub, gcr.io and the Trivy DB.
#   ci/tests/scan-image-digest-test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCAN="${ROOT}/ci/scripts/scan/scan-image-digest.sh"
WORK="$(mktemp -d)"; REG=reg-scan-test; PORT=5055; HOST="registry.scan-test.invalid"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
cleanup() { docker rm -f "${REG}" >/dev/null 2>&1 || true; rm -rf "${WORK}"; }
trap cleanup EXIT

# Non-localhost name so the registry is treated as remote/insecure, like nexus.homelab.local.
grep -q " ${HOST}$" /etc/hosts || echo "127.0.0.1 ${HOST}" | sudo tee -a /etc/hosts >/dev/null
mkdir -p "${WORK}/auth" "${WORK}/cfg"
docker run --rm --entrypoint htpasswd httpd:2 -Bbn ci testpass > "${WORK}/auth/htpasswd"
docker run -d --name "${REG}" -p "${PORT}:5000" -v "${WORK}/auth:/auth" \
  -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=r -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd \
  registry:2 >/dev/null
sleep 2
echo "{\"auths\":{\"${HOST}:${PORT}\":{\"auth\":\"$(printf ci:testpass | base64)\"}}}" > "${WORK}/cfg/config.json"
crane() { docker run --rm --network host -v "${WORK}/cfg:/cfg" -e DOCKER_CONFIG=/cfg gcr.io/go-containerregistry/crane:latest "$@"; }

crane copy --insecure --platform all gcr.io/distroless/static-debian12 "${HOST}:${PORT}/mc/ok:cand" >/dev/null 2>&1
crane copy --insecure --platform all alpine:3.18.0 "${HOST}:${PORT}/mc/vuln:cand" >/dev/null 2>&1
OK="${HOST}:${PORT}/mc/ok@$(crane digest --insecure "${HOST}:${PORT}/mc/ok:cand")"
VULN="${HOST}:${PORT}/mc/vuln@$(crane digest --insecure "${HOST}:${PORT}/mc/vuln:cand")"

cd "${WORK}"
export TRIVY_USERNAME=ci TRIVY_PASSWORD=testpass TRIVY_INSECURE=true
if "${SCAN}" "${HOST}:${PORT}/mc/ok:cand" 2>/dev/null; then fail "tag accepted"
else pass "tag refused"; fi
if "${SCAN}" "${OK}" >/dev/null 2>&1; then pass "clean image passes on amd64 + arm64"
else fail "clean image"; fi
for p in linux-amd64 linux-arm64; do   # MCO-64: every report, for every platform
  for f in "digest-${p}.json" "digest-${p}.txt" "digest-${p}.html" "digest-${p}.sarif" "digest-${p}-gate.txt"; do
    [ -s "image-scan/${f}" ] || fail "report missing: image-scan/${f}"
  done
done
pass "clean image: json/txt/html/sarif/gate reports for amd64 + arm64"
if grep -q '"version": "2.1.0"' image-scan/digest-linux-amd64.sarif; then pass "SARIF 2.1.0"
else fail "SARIF version"; fi
if [ "$(stat -c %u image-scan/digest-linux-amd64.html)" = "$(id -u)" ]; then pass "reports owned by the CI user"
else fail "report owner"; fi
rm -rf image-scan
if "${SCAN}" "${VULN}" linux/amd64 linux/arm64 >/dev/null 2>&1; then fail "vulnerable image passed"
else pass "vulnerable image refused"; fi
if [ -s image-scan/digest-linux-amd64.json ] && [ -s image-scan/digest-linux-arm64.json ]; then pass "both platforms reported although the first failed"
else fail "second platform not reported"; fi
if grep -q "CVE-" image-scan/digest-linux-arm64-gate.txt; then pass "gate report names the HIGH/CRITICAL findings"
else fail "gate report"; fi
if grep -q '"ruleId": "CVE-' image-scan/digest-linux-arm64.sarif; then pass "SARIF has CVE results"
else fail "SARIF results"; fi
CVE="$(grep -o 'CVE-[0-9]*-[0-9]*' image-scan/digest-linux-arm64-gate.txt | sort -u)"
{ echo "vulnerabilities:"; for c in ${CVE}; do printf '  - id: %s\n    statement: test\n' "$c"; done; } > .trivyignore.yaml
if "${SCAN}" "${VULN}" linux/arm64 >/dev/null 2>&1; then pass "accepting the CVEs passes the gate"
else fail "ignore file not applied"; fi
if grep -q "${CVE%%$'\n'*}" image-scan/digest-linux-arm64.json; then pass "full JSON still shows accepted CVEs"
else fail "accepted CVE hidden in full report"; fi
if grep -q "${CVE%%$'\n'*}" image-scan/digest-linux-arm64.sarif; then fail "accepted CVE in SARIF"
else pass "accepted CVEs left out of SARIF"; fi
rm -f .trivyignore.yaml
if "${SCAN}" "${OK}" linux/mips64 >/dev/null 2>&1; then fail "missing platform passed"
else pass "missing platform refused"; fi
if TRIVY_PASSWORD=wrong "${SCAN}" "${OK}" linux/amd64 >/dev/null 2>&1; then fail "wrong password passed"
else pass "wrong password refused"; fi
if TRIVY_INSECURE=false "${SCAN}" "${OK}" linux/amd64 >/dev/null 2>&1; then fail "HTTP without insecure passed"
else pass "HTTP needs TRIVY_INSECURE"; fi
echo "ALL CHECKS PASSED"
