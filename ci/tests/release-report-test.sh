#!/usr/bin/env bash
# Local test for release-report.sh when one job verifies and deploys (MCO-76). Needs python3 + PyYAML.
# Azure DevOps calls that job Failed for a rejected release review too, so its steps leave markers.
#   1. the report: rejected review, failed verify, failed deploy, cancelled, passed, lost markers
#   2. the two real steps from azure-pipelines.yml, with stub scripts, print the markers that 1 expects
#   3. the marker names in the audit stage match the job and step names
#   4. a rerun of the audit stage gives its artifacts a new name; the first attempt keeps the plain name
# Not covered: Azure itself handing the markers from one stage to the next.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
cd "$WORK"

report() {   # <job result> <verify marker> <deploy marker> [<health>] -> "verify|deploy|outcome"
  env -u JIRA_TOKEN CI_TOOL="Azure DevOps" RUN_ID=1 GIT_COMMIT_FULL=abc REPORT_DIR=out \
    RESULT_BUILD_TEST=Succeeded RESULT_RAW=Succeeded RESULT_IMAGE=success RESULT_SIGN=success \
    RESULT_DEPLOY_JOB="$1" RESULT_VERIFY="$2" RESULT_DEPLOY="$3" RESULT_HEALTH="${4:-Skipped}" \
    "$ROOT/ci/scripts/traceability/release-report.sh" summary > log.txt 2>&1 || { cat log.txt >&2; return 1; }
  python3 -c 'import json; e=json.load(open("out/evidence.json")); g=e["gates"]; print(g["verify_before_deploy"], g["deploy"], e["outcome"], sep="|")'
}
check() {   # <what> <expected> <report arguments>
  local what="$1" want="$2" got; shift 2
  got="$(report "$@")"
  [ "$got" = "$want" ] || fail "$what: got '$got', want '$want'"
  pass "$what: $got"
}
check "review rejected"        "NOT RUN|NOT RUN|NOT DEPLOYED"          Failed "" ""
check "signature check failed" "FAILED|NOT RUN|NOT DEPLOYED"           Failed started ""
check "deploy failed"          "PASSED|FAILED|FAILED"                  Failed success started
check "cancelled in verify"    "CANCELLED|NOT RUN|NOT DEPLOYED"        Canceled started ""
check "stage skipped"          "NOT RUN|NOT RUN|NOT DEPLOYED"          Skipped "" ""
check "deployed"               "PASSED|PASSED|DEPLOYED AND VERIFIED"   Succeeded success success Succeeded
! grep -q "step markers are missing" log.txt || fail "marker warning on a normal run"
check "markers lost"           "PASSED|PASSED|DEPLOYED AND VERIFIED"   Succeeded "" "" Succeeded
grep -q 'step markers are missing' log.txt || fail "no warning when the markers are lost"
check "one job per step (GitLab, GitHub)" "FAILED|NOT RUN|NOT DEPLOYED" "" failed skipped

python3 - "$ROOT/azure-pipelines.yml" <<'PY'
import sys, yaml
stages = {s["stage"]: s for s in yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["stages"]}
job = stages["ReleaseReviewAndDeployToSIL"]["jobs"][0]
audit = stages["AuditSummary"]["variables"]
base = f"stageDependencies.ReleaseReviewAndDeployToSIL.{job['deployment']}"
assert audit["RESULT_DEPLOY_JOB"] == f"$[ {base}.result ]", audit["RESULT_DEPLOY_JOB"]
steps = {s.get("name"): s for s in job["strategy"]["runOnce"]["deploy"]["steps"]}
for step, var in (("VerifyVars", "VERIFY_RESULT"), ("DeployVars", "DEPLOY_RESULT")):
    want = f"$[ {base}.outputs['{job['deployment']}.{step}.{var}'] ]"
    got = audit["RESULT_" + var.split("_")[0]]
    assert got == want, f"{got} != {want}"
    with open(f"{step}.sh", "w", encoding="utf-8") as f:
        f.write(steps[step]["bash"])
audit_steps = stages["AuditSummary"]["jobs"][0]["steps"]
names = [s.get("name") for s in audit_steps]
published = [i for i, s in enumerate(audit_steps) if s.get("task", "").startswith("PublishPipelineArtifact")]
assert names.index("AttemptSuffix") < min(published)
for i in published:
    assert audit_steps[i]["inputs"]["artifact"].endswith("$(ATTEMPT_SUFFIX)"), audit_steps[i]["inputs"]["artifact"]
with open("AttemptSuffix.sh", "w", encoding="utf-8") as f:
    f.write(audit_steps[names.index("AttemptSuffix")]["bash"])
PY
pass "marker names match in azure-pipelines.yml"

mkdir -p ci/scripts/verify ci/scripts/deploy
stub() { printf '#!/bin/sh\nexit %s\n' "$2" > "$1"; chmod +x "$1"; }
marker() {   # <step script> -> the last value the step sets, and the step's exit code
  local rc=0; bash "$1" > step.txt || rc=$?
  echo "$(sed -n 's/^##vso\[task.setvariable variable=[A-Z_]*;isOutput=true\]//p' step.txt | tail -1):$rc"
}
for pair in "VerifyVars.sh ci/scripts/verify/verify-before-deploy.sh" "DeployVars.sh ci/scripts/deploy/deploy-sil.sh"; do
  read -r step script <<< "$pair"
  stub "$script" 0; got="$(marker "$step")"; [ "$got" = success:0 ] || fail "$step on success: $got"
  stub "$script" 1; got="$(marker "$step")"; [ "$got" = started:1 ] || fail "$step on failure: $got"
  pass "$step: 'success' when the script passes; 'started' and a failed step when it fails"
done
for case in "1 1 " "2 1 -attempt-2.1" "1 2 -attempt-1.2"; do
  read -r s j want <<< "$case"
  got="$(SYSTEM_STAGEATTEMPT=$s SYSTEM_JOBATTEMPT=$j bash AttemptSuffix.sh)"
  [ "$got" = "##vso[task.setvariable variable=ATTEMPT_SUFFIX]$want" ] || fail "attempt $s.$j: $got"
done
pass "artifacts of a rerun get their own name"
echo "ALL PASSED"
