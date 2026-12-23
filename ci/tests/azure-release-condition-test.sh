#!/usr/bin/env bash
# Local test for the condition of the Azure release stage (MCO-79). Needs python3 + PyYAML.
#   1. the real condition from azure-pipelines.yml, evaluated for every result a stage can have
#   2. stage 4 has one step that may fail without failing the stage: the Dependency-Track upload.
#      A gate with continueOnError would now reach the release review, so this fails if one is added.
# Not covered: Azure's own evaluation. Only the functions this condition uses are imitated.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "${ROOT}/azure-pipelines.yml" <<'PY'
import re, sys, yaml

stages = {s["stage"]: s for s in yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["stages"]}
condition = stages["ReleaseReviewAndDeployToSIL"]["condition"]
FUNCTIONS = {"and_": lambda *a: all(a), "in_": lambda x, *a: x in a, "eq": lambda a, b: a == b, "ne": lambda a, b: a != b}


def review_starts(audit="Succeeded", raw="Succeeded", image="Succeeded", branch="refs/heads/main", strategy="ANSIBLE"):
    results = {"AuditGate": audit, "PublishRawRelease": raw, "SecurityAndContainerPublish": image}
    e = condition.replace("${{ parameters.DEPLOY_STRATEGY }}", strategy)
    e = e.replace("variables['Build.SourceBranch']", repr(branch))
    e = re.sub(r"dependencies\.(\w+)\.result", lambda m: repr(results[m[1]]), e)
    e = re.sub(r"\b(and|in)\(", r"\1_(", e)
    return eval(e, {"__builtins__": {}}, FUNCTIONS)


def check(what, got, want):
    if got != want:
        sys.exit(f"FAIL: {what}: review starts = {got}, want {want}")
    print(f"PASS: {what}: review starts = {got}")


check("all stages passed", review_starts(), True)
check("Dependency-Track upload failed", review_starts(image="SucceededWithIssues"), True)
check("raw release switched off", review_starts(raw="Skipped"), True)
for result in ("Failed", "Canceled", "Skipped"):
    check(f"image stage {result}", review_starts(image=result), False)
for result in ("Failed", "Canceled", "Skipped", "SucceededWithIssues"):
    check(f"audit gate {result}", review_starts(audit=result), False)
for result in ("Failed", "Canceled", "SucceededWithIssues"):
    check(f"raw release {result}", review_starts(raw=result), False)
check("another branch", review_starts(branch="refs/heads/feature"), False)
check("DEPLOY_STRATEGY=SKIP", review_starts(strategy="SKIP"), False)

jobs = stages["SecurityAndContainerPublish"]["jobs"]
soft = [j["job"] for j in jobs if j.get("continueOnError")]
soft += [s.get("displayName") for j in jobs for s in j["steps"] if s.get("continueOnError")]
if soft != ["Send SBOMs to Dependency-Track (non-blocking)"]:
    sys.exit(f"FAIL: non-blocking steps in stage 4: {soft}")
print("PASS: the Dependency-Track upload is the only non-blocking step in stage 4")
PY
echo "ALL PASSED"
