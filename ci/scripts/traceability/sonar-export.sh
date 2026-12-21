#!/usr/bin/env bash
# Export the open SonarQube issues and security hotspots of the project as ONE JSON file that
# DefectDojo's "SonarQube Scan" parser reads (MCO-66). DefectDojo 3.6 removed its own SonarQube
# pull ("SonarQube API Import", Tool Configurations): in open source the pipeline now does the pull
# and defectdojo-push.sh pushes the file like any other report.
#
#   sonar-export.sh [out-dir]          default out-dir: sonarqube  ->  sonarqube/sonarqube-api.json
#
# What is exported (SonarQube Web API, read-only):
#   GET /api/issues/search    componentKeys=<project>, resolved=false   bugs, vulnerabilities, code smells
#   GET /api/hotspots/search  project=<project>, status=TO_REVIEW       hotspots not yet reviewed
# Open items only: an issue resolved in SonarQube (fixed, false positive, accepted) or a hotspot
# reviewed there drops out of the file, and DefectDojo's reimport closes it. SonarQube stays the
# place to triage Sonar's own findings.
# The file has the shape of the issues API answer (paging, components, issues) plus "hotspots",
# which is what the parser looks for. Two fields are normalised for that parser: a missing text
# field becomes "", and hotspot messageFormattings (a list of objects it cannot join) is dropped.
#
# Env:
#   SONAR_HOST_URL      e.g. http://nexus.homelab.local:9000                          required
#   SONAR_PROJECT_KEY   e.g. mission-control-api                                       required
#   SONAR_READ_TOKEN    user token of a user with Browse on the project. NOT the       required
#                       analysis token (an analysis token can only run analysis). Read from the
#                       environment by Python, never on argv, never printed.
# Exit: 0 file written; 1 SonarQube refused or unreachable; 2 bad usage.
set -euo pipefail
OUT_DIR="${1:-sonarqube}"
: "${SONAR_HOST_URL:?set SONAR_HOST_URL}"
: "${SONAR_PROJECT_KEY:?set SONAR_PROJECT_KEY}"
: "${SONAR_READ_TOKEN:?set SONAR_READ_TOKEN (user token with Browse on the project, not the analysis token)}"
[[ "${SONAR_PROJECT_KEY}" =~ ^[A-Za-z0-9._:-]+$ ]] || { echo "Unexpected characters in SONAR_PROJECT_KEY" >&2; exit 2; }
mkdir -p "${OUT_DIR}"

python3 -I - "${SONAR_HOST_URL%/}" "${SONAR_PROJECT_KEY}" "${OUT_DIR}/sonarqube-api.json" <<'PY'
import json, os, sys, urllib.error, urllib.parse, urllib.request
base, project, out = sys.argv[1:]
token = os.environ["SONAR_READ_TOKEN"]
PAGE, CAP = 500, 10000   # SonarQube answers at most 10,000 results per search

def get(path, **q):
    req = urllib.request.Request(f"{base}{path}?{urllib.parse.urlencode(q)}")
    req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        hint = {401: " (token wrong or expired)", 403: " (the token's user needs Browse on the project; an analysis token cannot read issues)",
                404: " (project key not found)"}.get(e.code, "")
        sys.exit(f"SonarQube {path}: HTTP {e.code}{hint}")
    except OSError as e:
        sys.exit(f"SonarQube {base} unreachable: {e}")

def all_pages(path, key, **q):
    items, comps, page, total = [], {}, 1, 0
    while True:
        d = get(path, p=page, ps=PAGE, **q)
        items += d.get(key, [])
        for c in d.get("components", []):
            comps[c.get("key")] = c
        total = (d.get("paging") or {}).get("total", d.get("total", 0))
        if len(items) >= min(total, CAP) or not d.get(key):
            break
        page += 1
    if total > CAP:
        print(f"WARNING: {path}: {total} results, SonarQube returns the first {CAP} only", file=sys.stderr)
    return items, comps

issues, comps = all_pages("/api/issues/search", "issues", componentKeys=project, resolved="false")
hotspots, hcomps = all_pages("/api/hotspots/search", "hotspots", project=project, status="TO_REVIEW")
comps.update(hcomps)
for i in issues:
    for f in ("key", "rule", "component", "project", "status", "message", "scope", "type", "severity"):
        i[f] = i.get(f) or ""
for h in hotspots:
    for f in ("key", "component", "project", "securityCategory", "status", "message", "ruleKey", "vulnerabilityProbability"):
        h[f] = h.get(f) or ""
    h.pop("messageFormattings", None)
doc = {"paging": {"pageIndex": 1, "pageSize": len(issues), "total": len(issues)},
       "components": list(comps.values()) or [{"key": project}], "issues": issues, "hotspots": hotspots}
json.dump(doc, open(out, "w"), indent=1)
types = {}
for i in issues:
    types[i["type"]] = types.get(i["type"], 0) + 1
print(f"--> [SONAR] {project}: {len(issues)} open issue(s) {json.dumps(types, sort_keys=True)}, "
      f"{len(hotspots)} hotspot(s) to review -> {out}")
PY
