#!/usr/bin/env bash
# STAGE 6: probe the ingress; if healthy, run a ZAP API scan (DAST). If not, climb the
# recovery ladder:
#   phase 1  ansible/rollback.yml, probe again; on success comment on Jira  -> exit 2 (degraded)
#   phase 2  rollback failed: ansible/fail_safe.yml locks the node in 503    -> exit 1
# With DEPLOY_STRATEGY=K3S (MCO-87) every labelled node is probed, ZAP scans the first one, phase 1 commits
# the previous state to the deploy branch (MCO-93), and phase 2 only collects diagnostics (there is no 503 lock).
# Exit codes: 0 healthy, 2 recovered by rollback (adapters show a warning / UNSTABLE), 1 double fault.
#
# Env: DEPLOY_STRATEGY (default K3S; it needs lib/k3s-access.sh and lib/gitops.sh env instead of DEPLOY_HOST_IP and
#      sil-access.sh, and ignores HEALTH_URL and INGRESS_PORT),
#      DEPLOY_HOST_IP, TARGET_RELEASE_TAG, HEALTH_URL (or INGRESS_PORT + HEALTH_CHECK_ENDPOINT),
#      JIRA_* for lib/jira-comment.sh, plus lib/sil-access.sh env (only used if recovery is needed).
#      DAST_REPORT_DIR (default dast-reports), ZAP_IMAGE (default: pinned in ci/tool-images.conf).
#      ZAP_POLICY  informational (default): alerts are reported, never block (-I; no rules
#                  file sets FAIL-level alerts). enforce: any WARN alert fails the run -> exit 3.
# Exit 3 = DAST failed; the deploy itself is healthy. Under either policy this includes a scan that
#          did not run or got no 2xx answer from any endpoint in ci/zap/openapi.json (MCO-71).
set -euo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${DEPLOY_STRATEGY:-K3S}" = K3S ]; then
  # shellcheck source=../lib/k3s-access.sh
  . "$SCRIPTS/lib/k3s-access.sh"
  NODE_URLS="$(k3s_node_urls)"
  INGRESS="${NODE_URLS%%$'\n'*}"
  mapfile -t HEALTH_URLS <<< "$NODE_URLS"
  HEALTH_URLS=("${HEALTH_URLS[@]/%/${HEALTH_CHECK_ENDPOINT:-/health}}")   # append the path to each
else
  : "${DEPLOY_HOST_IP:?}"
  INGRESS="http://${DEPLOY_HOST_IP}:${INGRESS_PORT:-8085}"
  HEALTH_URLS=("${HEALTH_URL:-${INGRESS}${HEALTH_CHECK_ENDPOINT:-/health}}")
fi
probe() {   # probe <retries>   (every URL must answer)
  local url
  for url in "${HEALTH_URLS[@]}"; do
    curl --fail --retry "$1" --retry-delay 2 --max-time 5 "$url" || return 1
  done
}
HOST_WORKSPACE="${HOST_WORKSPACE:-$PWD}"
DAST_REPORT_DIR="${DAST_REPORT_DIR:-dast-reports}"
# shellcheck source=../lib/tool-images.sh
. "$SCRIPTS/lib/tool-images.sh"   # ZAP_IMAGE, ANSIBLE_IMAGE (pinned)
ZAP_POLICY="${ZAP_POLICY:-informational}"
case "$ZAP_POLICY" in informational|enforce) ;; *) echo "ZAP_POLICY must be informational or enforce" >&2; exit 1;; esac
# ZAP runs as uid 1000 and writes its reports here. Grant only that uid, never world-write.
mkdir -p "$DAST_REPORT_DIR"
if [ "$(stat -c %u "$DAST_REPORT_DIR")" != 1000 ]; then
  if command -v setfacl >/dev/null 2>&1; then setfacl -m u:1000:rwx "$DAST_REPORT_DIR"
  else echo "WARNING: no setfacl and report dir not owned by uid 1000; ZAP may fail to write reports" >&2; fi
fi

echo "=== [STAGE 6] POLLING INGRESS ENDPOINT: ${HEALTH_URLS[*]} ==="
if probe 5; then
  echo; echo "SUCCESS: target ingress healthy on primary slot."
  echo "--> [DAST] OWASP ZAP API scan against ${INGRESS} (policy: ${ZAP_POLICY})..."
  # Report names stay zap-baseline-*: DefectDojo and the evidence bundle read them.
  ZAP_ARGS=(-r zap-baseline-report.html -J zap-baseline-report.json -x zap-baseline-report.xml)   # XML: the format DefectDojo reads (MCO-66)
  [ "$ZAP_POLICY" = informational ] && ZAP_ARGS+=(-I)
  COVERAGE="$DAST_REPORT_DIR/zap-coverage.txt"   # written by ci/zap/coverage_hook.py
  rm -f "$COVERAGE"                              # never judge this scan by an older file
  zrc=0
  docker run --rm --network host \
    -v "$HOST_WORKSPACE/$DAST_REPORT_DIR:/zap/wrk:rw" \
    -v "$HOST_WORKSPACE/ci/zap:/zap/api:ro" \
    "$ZAP_IMAGE" zap-api-scan.py -t /zap/api/openapi.json -f openapi -O "$INGRESS" \
    --hook /zap/api/coverage_hook.py "${ZAP_ARGS[@]}" || zrc=$?
  if [ "$zrc" -ne 0 ]; then
    echo "DAST: ZAP API scan exit ${zrc} under policy '${ZAP_POLICY}' (report: ${DAST_REPORT_DIR}/)" >&2
    exit 3
  fi
  if ! grep -q '^covered ' "$COVERAGE" 2>/dev/null; then
    echo "DAST: ZAP got no 2xx answer from any endpoint in ci/zap/openapi.json, so nothing was scanned." >&2
    exit 3
  fi
  echo "DAST coverage: $(grep -c '^covered ' "$COVERAGE") of $(wc -l < "$COVERAGE") endpoints answered 2xx."
  if grep -q '^missed ' "$COVERAGE"; then
    echo "WARNING: not covered by ZAP: $(sed -n 's/^missed //p' "$COVERAGE" | paste -sd' ')" >&2
  fi
  exit 0
fi

echo "WARNING: primary verification failed. Phase 1: automated rollback..." >&2
# shellcheck source=../lib/jira-comment.sh
. "$SCRIPTS/lib/jira-comment.sh"

if [ "${DEPLOY_STRATEGY:-K3S}" = K3S ]; then
  # shellcheck source=../lib/gitops.sh
  . "$SCRIPTS/lib/gitops.sh"
  gitops_diagnostics
  k3s_diagnostics
  if gitops_open && gitops_rollback "${TARGET_RELEASE_TAG:?}" && probe 3; then
    echo; echo "RECOVERY CONFIRMED: K3s is back on the previous release." >&2
    jira_comment "DEGRADED DEPLOYMENT ALERT: release candidate [${TARGET_RELEASE_TAG:-unknown}] failed the post-deployment probe on K3s. Automated rollback succeeded. The K3s nodes run the previous release."
    exit 2
  fi
  echo "CRITICAL DOUBLE FAULT: rollback on K3s failed; manual action required." >&2
  exit 1
fi

# shellcheck source=../lib/sil-access.sh
. "$SCRIPTS/lib/sil-access.sh"

if sil_ansible rollback.yml && probe 3; then
  echo; echo "RECOVERY CONFIRMED: rollback succeeded; node in DEGRADED single-slot mode." >&2
  jira_comment "DEGRADED DEPLOYMENT ALERT: release candidate [${TARGET_RELEASE_TAG:-unknown}] failed the post-deployment probe. Automated rollback succeeded. SIL node is running in DEGRADED SINGLE-SLOT MODE on the previous baseline."
  exit 2
fi

echo "CRITICAL DOUBLE FAULT: rollback failed. Phase 2: fail-safe 503 lockdown..." >&2
sil_ansible fail_safe.yml || echo "CRITICAL: fail-safe playbook ALSO failed; manual action required." >&2
exit 1
