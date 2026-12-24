#!/usr/bin/env bash
# Local test for the DAST part of ci/scripts/deploy/verify-and-recover.sh and for ci/zap/ (MCO-71).
# Offline: 'docker' and 'curl' are stand-ins, so this checks our logic, not ZAP itself.
#   ci/tests/dast-scan-test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'rm -rf "${WORK}"' EXIT

# --- The endpoint list matches the routes in Program.cs, both ways.
routes="$(grep -oE 'app\.Map(Get|Post|Put|Delete|Patch|HealthChecks)\("[^"]+"' "${ROOT}/src/MissionControl.Api/Program.cs" \
  | sed -E 's/.*\("([^"]+)"/\1/' | sort)"
spec="$(python3 -c 'import json,sys; print("\n".join(sorted(json.load(open(sys.argv[1]))["paths"])))' "${ROOT}/ci/zap/openapi.json" | sort)"
[ -n "${routes}" ] || fail "no routes found in Program.cs"
if [ "${routes}" = "${spec}" ]; then pass "openapi.json lists every route in Program.cs"
else diff <(echo "${routes}") <(echo "${spec}") >&2 || true; fail "openapi.json and Program.cs differ (< Program.cs, > openapi.json)"; fi

# --- The hook counts only 2xx answers, and is loaded the way ZAP does it (no __file__).
if python3 - "${ROOT}/ci/zap" "${WORK}" <<'EOF_PY'
import sys
from importlib.machinery import SourceFileLoader
from types import ModuleType
src, work = sys.argv[1:]
loader = SourceFileLoader("zap_hooks", src + "/coverage_hook.py")
hook = ModuleType(loader.name)
loader.exec_module(hook)
hook.SPEC, hook.REPORT = src + "/openapi.json", work + "/cov.txt"
def msg(path, status):
    return {"requestHeader": f"GET http://node:8085{path} HTTP/1.1\r\nhost: node\r\n\r\n",
            "responseHeader": f"HTTP/1.1 {status}\r\nServer: x\r\n\r\n"}
class Zap:
    class core:
        messages = staticmethod(lambda: [msg("/health", "200 OK"), msg("/healthz?x=1", "200 OK"),
            msg("/weatherforecast", "404 Not Found"), msg("/api/sensors/health", "503 Unavailable"),
            {"requestHeader": "", "responseHeader": ""}])
hook.zap_pre_shutdown(Zap)
got = open(work + "/cov.txt").read().split("\n")
assert got == ["covered /health", "covered /healthz", "missed /weatherforecast", "missed /api/sensors/health", "missed /api/sensors/telemetry", ""], got
EOF_PY
then pass "hook: 2xx is covered; 404, 503 and empty answers are not"; else fail "coverage hook"; fi

# --- verify-and-recover.sh with a fake docker: writes $COVERAGE_LINES, exits $ZAP_RC.
mkdir -p "${WORK}/bin" "${WORK}/ws"
printf '#!/bin/sh\nexit 0\n' > "${WORK}/bin/curl"
cat > "${WORK}/bin/docker" <<'EOF_DOCKER'
#!/bin/sh
echo "$*" > "$DOCKER_ARGS_FILE"
[ -z "${COVERAGE_LINES:-}" ] || printf '%s\n' "$COVERAGE_LINES" > dast-reports/zap-coverage.txt
exit "${ZAP_RC:-0}"
EOF_DOCKER
chmod +x "${WORK}/bin/curl" "${WORK}/bin/docker"
cd "${WORK}/ws"
expect() {   # expect <exit code> <text in output> <name> [VAR=value ...]
  local want="$1" text="$2" name="$3" rc=0; shift 3
  env PATH="${WORK}/bin:${PATH}" DOCKER_ARGS_FILE="${WORK}/args" DEPLOY_HOST_IP=192.0.2.1 "$@" \
    "${ROOT}/ci/scripts/deploy/verify-and-recover.sh" >"${WORK}/out" 2>&1 || rc=$?
  if [ "${rc}" -eq "${want}" ] && grep -qF -- "${text}" "${WORK}/out"; then pass "${name} (exit ${rc})"
  else cat "${WORK}/out" >&2; fail "${name}: exit ${rc}, wanted ${want} and '${text}'"; fi
}
expect 0 "2 of 2 endpoints" "all endpoints covered" COVERAGE_LINES=$'covered /a\ncovered /b'
expect 0 "not covered by ZAP: /b /c" "some missed: passes with a warning" COVERAGE_LINES=$'covered /a\nmissed /b\nmissed /c'
expect 3 "nothing was scanned" "no endpoint covered fails, even when informational" COVERAGE_LINES=$'missed /a\nmissed /b'
echo "covered /old" > dast-reports/zap-coverage.txt
expect 3 "nothing was scanned" "an older coverage file is not trusted"
expect 3 "exit 2 under policy 'enforce'" "enforce: a ZAP warning fails" ZAP_POLICY=enforce ZAP_RC=2 COVERAGE_LINES="covered /a"
if grep -q -- ' -I' "${WORK}/args"; then fail "enforce still passes -I"; else pass "enforce does not pass -I"; fi
expect 0 "1 of 1" "informational run" COVERAGE_LINES="covered /a"
if grep -q -- "zap-api-scan.py -t /zap/api/openapi.json -f openapi -O http://192.0.2.1:8085 .* -I" "${WORK}/args"; then
  pass "ZAP gets the endpoint list, the node's address and -I"
else cat "${WORK}/args" >&2; fail "docker arguments"; fi
echo "All DAST tests passed."
