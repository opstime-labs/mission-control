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
"${SCAN}" "${VULN}" linux/arm64 >/dev/null 2>&1 && fail "vulnerable arm64 passed" || pass "vulnerable arm64 refused"
"${SCAN}" "${OK}" linux/mips64 >/dev/null 2>&1 && fail "missing platform passed" || pass "missing platform refused"
TRIVY_PASSWORD=wrong "${SCAN}" "${OK}" linux/amd64 >/dev/null 2>&1 && fail "wrong password passed" || pass "wrong password refused"
TRIVY_INSECURE=false "${SCAN}" "${OK}" linux/amd64 >/dev/null 2>&1 && fail "HTTP without insecure passed" || pass "HTTP needs TRIVY_INSECURE"
echo "ALL CHECKS PASSED"
