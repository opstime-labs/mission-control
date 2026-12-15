#!/usr/bin/env bash
# STAGE 6: probe the ingress; if healthy, run a ZAP baseline (DAST) scan. If not, climb the
# recovery ladder:
#   phase 1  ansible/rollback.yml, probe again; on success comment on Jira  -> exit 2 (degraded)
#   phase 2  rollback failed: ansible/fail_safe.yml locks the node in 503    -> exit 1
# Exit codes: 0 healthy, 2 recovered by rollback (adapters show a warning / UNSTABLE), 1 double fault.
#
# Env: DEPLOY_HOST_IP, TARGET_RELEASE_TAG, HEALTH_URL (or INGRESS_PORT + HEALTH_CHECK_ENDPOINT),
#      JIRA_* for lib/jira-comment.sh, plus lib/sil-access.sh env (only used if recovery is needed).
#      DAST_REPORT_DIR (default dast-reports), ZAP_IMAGE (default: pinned in ci/tool-images.conf).
set -euo pipefail
: "${DEPLOY_HOST_IP:?}"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
INGRESS="http://${DEPLOY_HOST_IP}:${INGRESS_PORT:-8085}"
HEALTH_URL="${HEALTH_URL:-${INGRESS}${HEALTH_CHECK_ENDPOINT:-/health}}"
HOST_WORKSPACE="${HOST_WORKSPACE:-$PWD}"
DAST_REPORT_DIR="${DAST_REPORT_DIR:-dast-reports}"
# shellcheck source=lib/tool-images.sh
. "$SCRIPTS/lib/tool-images.sh"   # ZAP_IMAGE, ANSIBLE_IMAGE (pinned)
mkdir -p "$DAST_REPORT_DIR"; chmod 777 "$DAST_REPORT_DIR"   # ZAP runs as uid 1000

echo "=== [STAGE 6] POLLING INGRESS ENDPOINT: ${HEALTH_URL} ==="
if curl --fail --retry 5 --retry-delay 2 --max-time 5 "$HEALTH_URL"; then
  echo; echo "SUCCESS: target ingress healthy on primary slot."
  echo "--> [DAST gate] OWASP ZAP baseline scan against ${INGRESS}..."
  docker run --rm --network host \
    -v "$HOST_WORKSPACE/$DAST_REPORT_DIR:/zap/wrk:rw" \
    "$ZAP_IMAGE" zap-baseline.py -t "$INGRESS" \
    -r zap-baseline-report.html -J zap-baseline-report.json -I
  exit 0
fi

echo "WARNING: primary verification failed. Phase 1: automated rollback..." >&2
# shellcheck source=lib/sil-access.sh
. "$SCRIPTS/lib/sil-access.sh"
# shellcheck source=lib/jira-comment.sh
. "$SCRIPTS/lib/jira-comment.sh"

if sil_ansible rollback.yml && curl --fail --retry 3 --retry-delay 2 --max-time 5 "$HEALTH_URL"; then
  echo; echo "RECOVERY CONFIRMED: rollback succeeded; node in DEGRADED single-slot mode." >&2
  jira_comment "DEGRADED DEPLOYMENT ALERT: release candidate [${TARGET_RELEASE_TAG:-unknown}] failed the post-deployment probe. Automated rollback succeeded. SIL node is running in DEGRADED SINGLE-SLOT MODE on the previous baseline."
  exit 2
fi

echo "CRITICAL DOUBLE FAULT: rollback failed. Phase 2: fail-safe 503 lockdown..." >&2
sil_ansible fail_safe.yml || echo "CRITICAL: fail-safe playbook ALSO failed; manual action required." >&2
exit 1
