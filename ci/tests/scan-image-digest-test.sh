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
"${SCAN}" "${HOST}:${PORT}/mc/ok:cand" 2>/dev/null && fail "tag accepted" || pass "tag refused"
"${SCAN}" "${OK}" >/dev/null 2>&1 && pass "clean image passes on amd64 + arm64" || fail "clean image"
for p in linux-amd64 linux-arm64; do   # MCO-64: every report, for every platform
  for f in "digest-${p}.json" "digest-${p}.txt" "digest-${p}.html" "digest-${p}.sarif" "digest-${p}-gate.txt"; do
    [ -s "image-scan/${f}" ] || fail "report missing: image-scan/${f}"
  done
done
pass "clean image: json/txt/html/sarif/gate reports for amd64 + arm64"
grep -q '"version": "2.1.0"' image-scan/digest-linux-amd64.sarif && pass "SARIF 2.1.0" || fail "SARIF version"
[ "$(stat -c %u image-scan/digest-linux-amd64.html)" = "$(id -u)" ] && pass "reports owned by the CI user" || fail "report owner"
rm -rf image-scan
"${SCAN}" "${VULN}" linux/amd64 linux/arm64 >/dev/null 2>&1 && fail "vulnerable image passed" || pass "vulnerable image refused"
[ -s image-scan/digest-linux-amd64.json ] && [ -s image-scan/digest-linux-arm64.json ] \
  && pass "both platforms reported although the first failed" || fail "second platform not reported"
grep -q "CVE-" image-scan/digest-linux-arm64-gate.txt && pass "gate report names the HIGH/CRITICAL findings" || fail "gate report"
grep -q '"ruleId": "CVE-' image-scan/digest-linux-arm64.sarif && pass "SARIF has CVE results" || fail "SARIF results"
CVE="$(grep -o 'CVE-[0-9]*-[0-9]*' image-scan/digest-linux-arm64-gate.txt | sort -u)"
{ echo "vulnerabilities:"; for c in ${CVE}; do printf '  - id: %s\n    statement: test\n' "$c"; done; } > .trivyignore.yaml
"${SCAN}" "${VULN}" linux/arm64 >/dev/null 2>&1 && pass "accepting the CVEs passes the gate" || fail "ignore file not applied"
grep -q "${CVE%%$'\n'*}" image-scan/digest-linux-arm64.json && pass "full JSON still shows accepted CVEs" || fail "accepted CVE hidden in full report"
grep -q "${CVE%%$'\n'*}" image-scan/digest-linux-arm64.sarif && fail "accepted CVE in SARIF" || pass "accepted CVEs left out of SARIF"
rm -f .trivyignore.yaml
"${SCAN}" "${OK}" linux/mips64 >/dev/null 2>&1 && fail "missing platform passed" || pass "missing platform refused"
TRIVY_PASSWORD=wrong "${SCAN}" "${OK}" linux/amd64 >/dev/null 2>&1 && fail "wrong password passed" || pass "wrong password refused"
TRIVY_INSECURE=false "${SCAN}" "${OK}" linux/amd64 >/dev/null 2>&1 && fail "HTTP without insecure passed" || pass "HTTP needs TRIVY_INSECURE"
echo "ALL CHECKS PASSED"
