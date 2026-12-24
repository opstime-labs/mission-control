#!/usr/bin/env bash
# Push this run's scan reports to DefectDojo (MCO-66): one place to see, triage and track the
# findings of every scanner across runs. Runs at the end of the pipeline, next to the evidence
# bundle, and changes nothing in it: the release report zip, index.html and the Markdown run summary
# stay the record of the run; DefectDojo is the working view across runs.
#
#   defectdojo-push.sh [name[=path] ...]
#
# Arguments are report folders with the same names as evidence-bundle.sh (path defaults to name),
# so CI tools that download artifacts elsewhere map them the same way, e.g.
# secret-scan=ci-artifacts/secret-scan-report. Default: secret-scan iac-scan vuln-scan lint-scan
# licence-scan image-scan native-scan dast-reports sonarqube. A folder or file that is absent is listed as "not present",
# not an error (the job was off or skipped).
#
# What goes where (DefectDojo built-in parsers):
#   secret-scan/gitleaks-report.json     Gitleaks Scan               "gitleaks (git history)"
#   iac-scan/iac-full.json               Trivy Scan                  "Trivy IaC (config)"
#   vuln-scan/vuln-full.json             Trivy Scan                  "Trivy dependencies (NuGet lock files)"
#   vuln-scan/native-full.json           Trivy Scan                  "Trivy dependencies (C libraries)"
#   licence-scan/licence-findings.json   Trivy Scan                  "Trivy licences (NuGet)"
#                                        (HIGH/CRITICAL only, no tests/: ci/trivy-licence.yaml, MCO-70)
#   lint-scan/hadolint-full.json         Hadolint Dockerfile check   "hadolint (Dockerfiles)"
#   lint-scan/shellcheck-full.json       ShellCheck Scan             "ShellCheck (ci and infra scripts)"
#                                        (json1 report; the comments list is what the parser reads)
#   image-scan/digest-<platform>.json    Trivy Scan                  "Trivy image <platform>" (the pushed digest)
#   dast-reports/zap-baseline-report.xml ZAP Scan                    "ZAP baseline (SIL ingress)"
#   sonarqube/sonarqube-api.json         SonarQube Scan              "SonarQube (open issues + hotspots)"
#                                        (written by sonar-export.sh from the SonarQube API, right before)
#   native-scan/cppcheck.xml             Cppcheck Scan               "cppcheck (src/native)"
#   native-scan/clang-tidy.txt           SARIF                       "clang-tidy (src/native)"
#   native-scan/gcc-analyzer.txt         SARIF                       "gcc -fanalyzer (src/native)"
#                                        (diag-to-sarif.py converts all three to SARIF, the only
#                                        format those two parsers read)
#   codeql/<language>.sarif              CodeQL Scan                 "CodeQL <language>"
#                                        (not in the default list: codeql.yml pushes it on its own)
#   gitlab-sast/gl-sast-report.json      GitLab SAST Report          "GitLab SAST (Semgrep)"
#                                        (not in the default list: only GitLab has this job, MCO-77)
#
# Layout in DefectDojo (created on first push, auto_create_context):
#   product type DEFECTDOJO_PRODUCT_TYPE (MissionControl) / product DEFECTDOJO_PRODUCT (mission-control)
#   / engagement "CI <tool> <branch>" (one per CI tool and branch) / one test per report above.
# Every run REIMPORTS into the same tests: a finding that is gone is closed (mitigated), a new one
# is added, an unchanged one is left alone. Each test records version (release tag), build id
# (run number), commit and branch, so DefectDojo shows which run last saw a finding.
#
# Env:
#   DEFECTDOJO_URL       e.g. http://defectdojo.homelab.local:8092                     required
#   DEFECTDOJO_API_KEY   API v2 key of the CI user (written to a 600 curl config,      required
#                        never on argv, never printed)
#   DEFECTDOJO_PRODUCT_TYPE / DEFECTDOJO_PRODUCT   default MissionControl / mission-control
#   CI_TOOL BRANCH RUN_ID RUN_URL TARGET_RELEASE_TAG GIT_COMMIT_FULL SHORT_SHA       describe the run
#   DEFECTDOJO_REPORT    summary file (default defectdojo/defectdojo-push.txt; upload as an artifact)
#   DEFECTDOJO_TIMEOUT   seconds per upload (default 300)
# Exit: 0 when every present report was accepted, 1 if any upload failed, 2 on bad usage.
# The pipelines run this step non-blocking: DefectDojo is a view, not a gate.
set -euo pipefail
ROOT="$PWD"
HERE="$(cd "$(dirname "$0")" && pwd)"
abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$ROOT" "$1" ;; esac; }
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
unset_macro() { case "${1:-}" in '$('*) printf '' ;; *) printf '%s' "${1:-}" ;; esac; }   # Azure $(VAR) literal

: "${DEFECTDOJO_URL:?set DEFECTDOJO_URL (DefectDojo base URL)}"
: "${DEFECTDOJO_API_KEY:?set DEFECTDOJO_API_KEY (DefectDojo API v2 key)}"
URL="${DEFECTDOJO_URL%/}"
PTYPE="${DEFECTDOJO_PRODUCT_TYPE:-MissionControl}"
PRODUCT="${DEFECTDOJO_PRODUCT:-mission-control}"
TOOL="${CI_TOOL:-ci}"
BRANCH="$(unset_macro "${BRANCH:-}")"; BRANCH="${BRANCH:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)}"
VERSION="$(unset_macro "${TARGET_RELEASE_TAG:-}")"
COMMIT="$(unset_macro "${GIT_COMMIT_FULL:-}")"; COMMIT="${COMMIT:-$(git rev-parse HEAD 2>/dev/null || true)}"
ENGAGEMENT="CI ${TOOL} ${BRANCH}"
TIMEOUT="${DEFECTDOJO_TIMEOUT:-300}"
REPORT="$(abs "${DEFECTDOJO_REPORT:-defectdojo/defectdojo-push.txt}")"
[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] || { echo "DEFECTDOJO_TIMEOUT must be a number of seconds" >&2; exit 2; }
# The key goes into a curl config file between quotes: refuse anything that could break out of them.
[[ "${DEFECTDOJO_API_KEY}" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "DEFECTDOJO_API_KEY has unexpected characters" >&2; exit 2; }
for v in "${PTYPE}" "${PRODUCT}" "${ENGAGEMENT}" "${VERSION}"; do
  [[ "${v}" =~ ^[A-Za-z0-9\ ._/+:-]*$ ]] || { echo "Refusing name with unexpected characters: '${v}'" >&2; exit 2; }
done

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
CURL_CONF="${WORK}/curl.conf"; ( umask 077; printf 'header = "Authorization: Token %s"\n' "${DEFECTDOJO_API_KEY}" > "${CURL_CONF}" )
mkdir -p "$(dirname "${REPORT}")"

if [ "$#" -eq 0 ]; then
  set -- secret-scan iac-scan vuln-scan lint-scan licence-scan image-scan native-scan dast-reports sonarqube
fi
declare -A DIR=()
for arg in "$@"; do
  name="${arg%%=*}"; src="${arg#*=}"
  case "$name" in ''|*/*|.|..) echo "Bad report name: '$arg' (use name or name=path)" >&2; exit 2 ;; esac
  DIR["$name"]="$(abs "$src")"
done

# Queue of uploads: "<file>|<scan type>|<test title>"
QUEUE=(); MISSING=()
want() {   # want <folder name> <file in it> <scan type> <test title>
  local d="${DIR[$1]:-}"
  [ -n "$d" ] || return 0   # folder not asked for
  if [ -s "$d/$2" ]; then QUEUE+=("$d/$2|$3|$4"); else MISSING+=("$1/$2"); fi
}
want secret-scan  gitleaks-report.json     "Gitleaks Scan"             "gitleaks (git history)"
want iac-scan     iac-full.json            "Trivy Scan"                "Trivy IaC (config)"
want vuln-scan    vuln-full.json           "Trivy Scan"                "Trivy dependencies (NuGet lock files)"
want vuln-scan    native-full.json         "Trivy Scan"                "Trivy dependencies (C libraries)"
want licence-scan licence-findings.json    "Trivy Scan"                "Trivy licences (NuGet)"
want lint-scan    hadolint-full.json       "Hadolint Dockerfile check" "hadolint (Dockerfiles)"
want lint-scan    shellcheck-full.json     "ShellCheck Scan"           "ShellCheck (ci and infra scripts)"
want dast-reports zap-baseline-report.xml  "ZAP Scan"                  "ZAP baseline (SIL ingress)"
want sonarqube    sonarqube-api.json       "SonarQube Scan"            "SonarQube (open issues + hotspots)"
want native-scan  cppcheck.xml             "Cppcheck Scan"             "cppcheck (src/native)"
want native-scan  clang-tidy.txt           "SARIF"                     "clang-tidy (src/native)"
want native-scan  gcc-analyzer.txt         "SARIF"                     "gcc -fanalyzer (src/native)"
want gitlab-sast  gl-sast-report.json      "GitLab SAST Report"        "GitLab SAST (Semgrep)"
if [ -n "${DIR[codeql]:-}" ]; then   # one test per CodeQL language (codeql-action writes <language>.sarif)
  found=no
  for f in "${DIR[codeql]}"/*.sarif; do
    [ -s "$f" ] || continue
    QUEUE+=("$f|CodeQL Scan|CodeQL $(basename "$f" .sarif)"); found=yes
  done
  [ "$found" = yes ] || MISSING+=("codeql/<language>.sarif")
fi
if [ -n "${DIR[image-scan]:-}" ]; then   # one test per platform of the PUSHED digest (not the local candidate)
  found=no
  for f in "${DIR[image-scan]}"/digest-*.json; do
    [ -s "$f" ] || continue
    case "$f" in *-gate*) continue ;; esac
    plat="$(basename "$f" .json)"; plat="${plat#digest-}"; plat="${plat/-//}"   # linux-amd64 -> linux/amd64
    QUEUE+=("$f|Trivy Scan|Trivy image ${plat}"); found=yes
  done
  [ "$found" = yes ] || MISSING+=("image-scan/digest-<platform>.json")
fi

json() {   # json <file> <python expression on d>  -> prints the value, empty if missing
  python3 -I -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
try: v=eval(sys.argv[2], {"__builtins__": {}, "len": len, "str": str}, {"d": d})
except Exception: v=None
print("" if v is None else v)' "$1" "$2"
}

{
  echo "DefectDojo push (MCO-66): ${URL}"
  echo "Product: ${PTYPE} / ${PRODUCT}   Engagement: ${ENGAGEMENT}"
  echo "Run: ${TOOL} #${RUN_ID:-?}  release ${VERSION:-none}  commit ${COMMIT:0:12}"
  echo
} > "${REPORT}"
echo "=== [DEFECTDOJO] ${#QUEUE[@]} report(s) -> ${PRODUCT} / ${ENGAGEMENT} ==="

FAILED=0; PRODUCT_ID=""
for item in "${QUEUE[@]}"; do
  IFS='|' read -r file scan_type title <<< "$item"
  upload="$file"
  if [ "$scan_type" = "ShellCheck Scan" ]; then
    # Our report is ShellCheck's json1 ({"comments": [...]}); DefectDojo reads the plain list.
    upload="${WORK}/shellcheck.json"
    python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1])); json.dump(d.get("comments", []) if isinstance(d, dict) else d, open(sys.argv[2], "w"))' "$file" "$upload"
  fi
  if [[ "$title" == *"(src/native)" ]]; then
    # The C gate writes compiler-style text (clang-tidy, gcc) and cppcheck XML; both DefectDojo
    # parsers here read SARIF only.
    upload="${WORK}/$(basename "${file%.*}").sarif"
    python3 -I "${HERE}/diag-to-sarif.py" "$file" "$upload" "${title% (*}" >/dev/null \
      || { echo "    could not convert ${file#"${ROOT}"/} to SARIF" >&2; echo "FAILED   ${title}: conversion" >> "${REPORT}"; FAILED=1; continue; }
  fi
  if [[ "$title" == "Trivy image "* ]]; then
    # Each build pushes a new digest, and DefectDojo hashes the Trivy target (image@sha256:...) into
    # every finding: the same CVE would be closed and re-opened on every run. Send the target as
    # repository only; the digest of this run stays in the evidence bundle and the test's version.
    upload="${WORK}/image.json"
    python3 -I -c 'import json,re,sys
def repo(t):
    if not isinstance(t, str): return t
    head, sep, rest = t.partition(" ")
    head = head.split("@", 1)[0]
    slash = head.rfind("/")
    if ":" in head[slash + 1:]: head = head[:slash + 1] + head[slash + 1:].split(":", 1)[0]
    return head + sep + rest
d = json.load(open(sys.argv[1]))
d["ArtifactName"] = repo(d.get("ArtifactName"))
for r in d.get("Results") or []: r["Target"] = repo(r.get("Target"))
json.dump(d, open(sys.argv[2], "w"))' "$file" "$upload"
  fi
  echo "--> ${title} (${scan_type}) <- ${file#"${ROOT}"/}"
  args=(--form-string "scan_type=${scan_type}" --form-string "test_title=${title}"
        --form-string "product_type_name=${PTYPE}" --form-string "product_name=${PRODUCT}"
        --form-string "engagement_name=${ENGAGEMENT}" --form-string "auto_create_context=true"
        --form-string "close_old_findings=true" --form-string "active=true" --form-string "verified=false"
        --form-string "minimum_severity=Info" --form-string "deduplication_execution_mode=async_wait"
        --form-string "branch_tag=${BRANCH}" --form-string "build_id=${RUN_ID:-}"
        --form-string "commit_hash=${COMMIT}" --form-string "tags=$(printf %s "${TOOL// /-}" | tr "[:upper:]" "[:lower:]")")
  [ -n "${VERSION}" ] && args+=(--form-string "version=${VERSION}")
  # --form-string: a value starting with @ or < is sent as text, never read as a file.
  code="$(curl -sS -K "${CURL_CONF}" --max-time "${TIMEOUT}" -o "${WORK}/resp.json" -w '%{http_code}' \
    -X POST "${URL}/api/v2/reimport-scan/" "${args[@]}" -F "file=@${upload};filename=$(basename "$file")")" \
    || { echo "    request failed (is ${URL} reachable?)" >&2; echo "FAILED   ${title}: no answer from ${URL}" >> "${REPORT}"; FAILED=1; continue; }
  if [ "${code}" != "201" ] && [ "${code}" != "200" ]; then
    echo "    refused: HTTP ${code}: $(head -c 500 "${WORK}/resp.json")" >&2
    case "${code}" in 401|403) echo "    ${code}: API key wrong, or the CI user lacks import rights on ${PRODUCT} (docs/defectdojo.md)" >&2 ;; esac
    echo "FAILED   ${title}: HTTP ${code}" >> "${REPORT}"; FAILED=1; continue
  fi
  # statistics.after: the test's findings now; statistics.delta: what this push changed (absent
  # when the push created the test).
  line="$(python3 -I -c 'import json,sys
try:
    d = json.load(open(sys.argv[1])); s = d.get("statistics") or {}
    t = lambda k: s["delta"][k]["total"]["total"]
    out = "test %s: %s active" % (d.get("test_id") or d.get("test"), s["after"]["total"]["active"])
    if "delta" in s:
        out += " (new %s, closed %s, reactivated %s, unchanged %s)" % (t("created"), t("closed"), t("reactivated"), t("untouched"))
    else:
        out += " (new test)"
    print(out)
except Exception:
    print("accepted")' "${WORK}/resp.json")"
  [ -n "${PRODUCT_ID}" ] || PRODUCT_ID="$(json "${WORK}/resp.json" 'd.get("product_id")')"
  echo "    ${line}"
  echo "OK       ${title}: ${line}" >> "${REPORT}"
done

{
  echo
  echo "Not present (job off, skipped, or failed before writing a report):"
  if [ "${#MISSING[@]}" -eq 0 ]; then echo "  (nothing)"; else for m in "${MISSING[@]}"; do echo "  $m"; done; fi
  [ -n "${PRODUCT_ID}" ] && echo && echo "Open: ${URL}/product/${PRODUCT_ID}/finding/open"
} >> "${REPORT}"
[ "${#MISSING[@]}" -eq 0 ] || echo "    not present: ${MISSING[*]}"
[ -n "${PRODUCT_ID}" ] && echo "    ${URL}/product/${PRODUCT_ID}/finding/open"
[ "${FAILED}" -eq 0 ] || { echo "DEFECTDOJO PUSH FAILED for at least one report (see ${REPORT#"${ROOT}"/})" >&2; exit 1; }
echo "--> [DEFECTDOJO] ${#QUEUE[@]} report(s) pushed"
