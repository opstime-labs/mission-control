#!/usr/bin/env bash
# Release report: the Jira comment built from what ACTUALLY ran, plus an evidence file.
# Replaces the hardcoded "passed SonarQube SAST, unit tests, and Trivy CVE gating" text: a gate
# that was switched off or skipped now says so. Every CI tool calls this; the CI file only maps
# its own job results to the RESULT_* variables below.
#
# Usage: release-report.sh rrr       before the approval: what passed, what is waiting
#        release-report.sh summary   after the run: outcome + evidence (audit summary)
#
# Env:
#   CI_TOOL RUN_ID RUN_URL BRANCH SHORT_SHA TARGET_RELEASE_TAG      describe the run
#   RESULT_BUILD_TEST RESULT_RAW RESULT_IMAGE RESULT_SIGN           job results: any of
#   RESULT_VERIFY RESULT_DEPLOY RESULT_HEALTH                       success|passed|Succeeded,
#                                                                   failure|failed|Failed,
#                                                                   skipped|Skipped|"" (not run),
#                                                                   cancelled|Canceled,
#                                                                   SucceededWithIssues|degraded,
#                                                                   pending (RESULT_VERIFY only:
#                                                                   runs later, right before deploy)
#   RESULT_DEPLOY_JOB   optional, for a CI tool that verifies and deploys in one job (Azure): that
#                       job's result. RESULT_VERIFY/RESULT_DEPLOY are then markers set by its steps:
#                       "started", "success", or empty (the step never started, for example
#                       because the release review was rejected)
#   TRIVY_SCAN          true|false  (false -> scan reported as OFF even if the image job passed)
#   IMAGE_REF           registry/repo@sha256:... (signed, deployed digest), optional
#   RAW_ARTIFACT_URL    Nexus URL of the raw tarball, optional
#   DEPLOY_SIL_AGENT_NAME DEPLOY_HOST_IP DEPLOY_STRATEGY K3S_API_URL   optional
#   GIT_COMMIT_FULL     40-char commit SHA for evidence.json (default: git rev-parse HEAD)
#   JIRA_API_URL JIRA_ISSUE JIRA_USER JIRA_TOKEN                    comment skipped if missing
#   REPORT_DIR          default release-report (repo root); upload it as a CI artifact
# Never fails the pipeline because of Jira: exits non-zero only on bad usage.
set -euo pipefail
KIND="${1:-}"
case "$KIND" in rrr|summary) ;; *) echo "usage: release-report.sh rrr|summary" >&2; exit 2 ;; esac
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/jira-comment.sh
. "$SCRIPTS/lib/jira-comment.sh"
REPORT_DIR="${REPORT_DIR:-release-report}"
mkdir -p "$REPORT_DIR"

norm() {   # one word per result, whatever the CI tool calls it
  case "$(printf %s "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    success|succeeded|passed|pass|ok)            echo PASSED ;;
    failure|failed|fail|error)                   echo FAILED ;;
    cancelled|canceled|aborted)                  echo CANCELLED ;;
    succeededwithissues|degraded|unstable)       echo DEGRADED ;;
    pending)                                     echo "PENDING (runs right before deploy)" ;;
    ""|skipped|not_run|notrun|none)              echo "NOT RUN" ;;
    *)                                           echo "UNKNOWN ($1)" ;;
  esac
}
B="$(norm "${RESULT_BUILD_TEST:-}")"
R="$(norm "${RESULT_RAW:-}")"
I="$(norm "${RESULT_IMAGE:-}")"
S="$(norm "${RESULT_SIGN:-}")"
V="$(norm "${RESULT_VERIFY:-}")"
D="$(norm "${RESULT_DEPLOY:-}")"
H="$(norm "${RESULT_HEALTH:-}")"
if [ -n "${RESULT_DEPLOY_JOB:-}" ]; then
  J="$(norm "$RESULT_DEPLOY_JOB")"
  step_result() {   # <marker> -> result of one step inside the shared job
    case "$J:$1" in
      PASSED:success|FAILED:success|CANCELLED:success|DEGRADED:success) echo PASSED ;;
      FAILED:|CANCELLED:)  echo "NOT RUN" ;;
      *)                   echo "$J" ;;   # started but not finished, or a job without a usable marker
    esac
  }
  # The job cannot pass without both steps, so a missing marker here means the CI file lost it.
  if [ "$J" = PASSED ] && [ "${RESULT_VERIFY:-}:${RESULT_DEPLOY:-}" != success:success ]; then
    echo "WARNING: the deploy job passed but its step markers are missing; using the job result." >&2
  fi
  V="$(step_result "${RESULT_VERIFY:-}")"
  D="$(step_result "${RESULT_DEPLOY:-}")"
fi
TRIVY="$(printf %s "${TRIVY_SCAN:-true}" | tr '[:upper:]' '[:lower:]')"
if [ "$TRIVY" != "true" ]; then T="OFF (TRIVY_SCAN=false)"; else T="$I"; fi

TARGET="${DEPLOY_SIL_AGENT_NAME:-SIL node} (${DEPLOY_HOST_IP:-?})"
[ "${DEPLOY_STRATEGY:-}" = K3S ] && TARGET="K3s nodes (${K3S_API_URL:-?})"

RUN="${CI_TOOL:-ci} run #${RUN_ID:-?}"
[ -n "${RUN_URL:-}" ] && RUN="[${RUN}|${RUN_URL}]"
LINES="* Build, unit tests, SonarQube SAST: ${B}
* Trivy scan (local candidate + pushed digest): ${T}
* Raw release published and signed: ${R}
* Image pushed as candidate: ${I}
* Image signed in Vault, release tags promoted: ${S}
* Signatures verified in Nexus before deploy: ${V}"

if [ "$KIND" = "rrr" ]; then
  # Ready only if every gate that guards the release actually passed (OFF/NOT RUN is not a pass).
  # Verify may be PENDING where the CI tool runs it inside the deploy job (GitHub, Azure, Jenkins).
  READY=yes
  for g in "$B" "$T" "$I" "$S"; do [ "$g" = "PASSED" ] || READY=no; done
  case "$V" in PASSED|PENDING*) ;; *) READY=no ;; esac
  if [ "$READY" = yes ]; then
    HEAD="RELEASE READINESS GATE: all release gates passed; candidate staged for SIL cutover."
  else
    HEAD="RELEASE READINESS GATE: NOT all release gates passed (see below)."
  fi
  TEXT="${HEAD}
${RUN} on ${BRANCH:-?} @ ${SHORT_SHA:-?}, release ${TARGET_RELEASE_TAG:-?}
${LINES}
* Target: ${TARGET}"
else
  OUTCOME="FAILED"
  [ "$D" = "PASSED" ] && [ "$H" = "PASSED" ] && OUTCOME="DEPLOYED AND VERIFIED"
  [ "$D" = "PASSED" ] && [ "$H" = "DEGRADED" ] && OUTCOME="DEPLOYED, ROLLED BACK (degraded)"
  [ "$D" = "PASSED" ] && [ "$H" = "NOT RUN" ] && OUTCOME="DEPLOYED, health check not run"
  [ "$D" = "NOT RUN" ] && [ "$OUTCOME" = "FAILED" ] && [ "$B" = "PASSED" ] && OUTCOME="NOT DEPLOYED"
  TEXT="CONFIGURATION AUDIT: ${OUTCOME}
${RUN} on ${BRANCH:-?} @ ${SHORT_SHA:-?}, release ${TARGET_RELEASE_TAG:-?}
${LINES}
* Deployed to ${TARGET}: ${D}
* Health probe + ZAP API scan: ${H}
* Image: ${IMAGE_REF:-none}
* Raw release: ${RAW_ARTIFACT_URL:-none}"
fi

printf '%s\n' "$TEXT" | tee "$REPORT_DIR/${KIND}.txt"

if [ "$KIND" = "summary" ]; then
  # Machine-readable evidence for auditors: one file per run, kept as a CI artifact.
  esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
  # Full 40-char SHA (MCO-65): a short SHA can become ambiguous; the audit record must not.
  FULL_SHA="${GIT_COMMIT_FULL:-$(git rev-parse HEAD 2>/dev/null || true)}"
  IMAGE_DIGEST=""; case "${IMAGE_REF:-}" in *@sha256:*) IMAGE_DIGEST="${IMAGE_REF##*@}" ;; esac
  cat > "$REPORT_DIR/evidence.json" <<EOF
{
  "ci_tool": "$(esc "${CI_TOOL:-}")",
  "run_id": "$(esc "${RUN_ID:-}")",
  "run_url": "$(esc "${RUN_URL:-}")",
  "branch": "$(esc "${BRANCH:-}")",
  "commit": "$(esc "${SHORT_SHA:-}")",
  "commit_full": "$(esc "$FULL_SHA")",
  "jira_issue": "$(esc "${JIRA_ISSUE:-}")",
  "release_tag": "$(esc "${TARGET_RELEASE_TAG:-}")",
  "image_ref": "$(esc "${IMAGE_REF:-}")",
  "image_digest": "$(esc "$IMAGE_DIGEST")",
  "raw_artifact_url": "$(esc "${RAW_ARTIFACT_URL:-}")",
  "outcome": "$(esc "$OUTCOME")",
  "gates": {
    "build_test_sast": "$B", "trivy": "$(esc "$T")", "raw_release": "$R",
    "image_push": "$I", "sign_and_promote": "$S", "verify_before_deploy": "$V",
    "deploy": "$D", "health_and_zap": "$H"
  }
}
EOF
  echo "--> Evidence written to $REPORT_DIR/evidence.json"
fi

jira_comment "$TEXT"
