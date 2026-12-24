#!/usr/bin/env bash
# Upload CycloneDX SBOMs to OWASP Dependency-Track (MCO-61). Runs after the SBOMs are signed
# (attest-sbom.sh), so what Dependency-Track monitors is the same inventory that is attested in Nexus.
#
#   dtrack-upload.sh <project-base> <version> <sbom.cdx.json> [...]
#   e.g. dtrack-upload.sh sensor-gateway v1.4.2 sbom/*.cdx.json
#
# One Dependency-Track project per SBOM file, created on first upload:
#   name    = <project-base>-<file name without "sbom-" and ".cdx.json">  (sensor-gateway-linux-amd64)
#   version = <version> (the release tag), marked as the latest version of that project.
# Each upload is waited for: the script fails if Dependency-Track rejects the BOM, reports the
# processing as FAILED, or does not finish within DTRACK_TIMEOUT. It does NOT fail on findings:
# Trivy (scan-image-digest.sh) is the release gate; Dependency-Track is the monitor that keeps
# re-checking stored SBOMs when new advisories appear. The pipelines run this step non-blocking.
#
# VEX (MCO-85): if the SBOM lists a third-party C library, the accepted CVEs of that library go along as
# CycloneDX VEX statements, made from .trivyignore.yaml by ci/scripts/lib/make_vex.py. Dependency-Track marks
# those findings NOT_AFFECTED with our reason and suppresses them. It applies a VEX only to findings that
# exist, so this runs after the SBOM is processed, and again for every release.
#
# Env:
#   DTRACK_URL      API base URL, e.g. http://dtrack.homelab.local:8091           required
#   DTRACK_API_KEY  service-account API key (BOM_UPLOAD, PROJECT_CREATION_UPLOAD,  required
#                   VIEW_PORTFOLIO, VULNERABILITY_ANALYSIS_UPDATE for the VEX). Read from env, written to a 600 curl config, never on argv.
#   DTRACK_UI_URL   web UI base URL, for the project links in the log (optional)
#   DTRACK_TAGS     comma-separated tags for new projects (default mission-control)
#   DTRACK_TIMEOUT  seconds to wait for each BOM to be processed (default 300)
#   DTRACK_DEFECTDOJO_ENGAGEMENT_ID  optional (MCO-66). When set, each project version is linked to
#                   that DefectDojo engagement (project properties defectdojo.engagementId and
#                   defectdojo.testTitle "Dependency-Track <project> <version>", and defectdojo.verified
#                   false: its findings arrive unverified like CI's, so only triage files them in Jira;
#                   Dependency-Track's default is verified), so Dependency-Track
#                   pushes its findings for this release to DefectDojo on its own schedule. Needs
#                   PORTFOLIO_MANAGEMENT_CREATE on the service account (infra/dependency-track/link-defectdojo.sh).
set -euo pipefail
BASE="${1:?usage: dtrack-upload.sh <project-base> <version> <sbom.cdx.json> [...]}"
VERSION="${2:?missing version}"
shift 2
[ "$#" -gt 0 ] || { echo "dtrack-upload.sh: no SBOM files given" >&2; exit 2; }
: "${DTRACK_URL:?set DTRACK_URL (Dependency-Track API base URL)}"
: "${DTRACK_API_KEY:?set DTRACK_API_KEY (service-account API key)}"
URL="${DTRACK_URL%/}"
UI="${DTRACK_UI_URL:-}"; UI="${UI%/}"
TAGS="${DTRACK_TAGS:-mission-control}"
TIMEOUT="${DTRACK_TIMEOUT:-300}"
[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] || { echo "DTRACK_TIMEOUT must be a number of seconds" >&2; exit 2; }
[[ "${BASE}${VERSION}" =~ ^[A-Za-z0-9._/+-]+$ ]] || { echo "Refusing project base/version with unexpected characters" >&2; exit 2; }
# The key goes into a curl config file between quotes: refuse anything that could break out of them.
[[ "${DTRACK_API_KEY}" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "DTRACK_API_KEY has unexpected characters" >&2; exit 2; }
DD_ENGAGEMENT="${DTRACK_DEFECTDOJO_ENGAGEMENT_ID:-}"
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
case "${DD_ENGAGEMENT}" in '$('*) DD_ENGAGEMENT="" ;; esac
[[ "${DD_ENGAGEMENT}" =~ ^[0-9]*$ ]] || { echo "DTRACK_DEFECTDOJO_ENGAGEMENT_ID must be a number" >&2; exit 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
CURL_CONF="${WORK}/curl.conf"; ( umask 077; printf 'header = "X-Api-Key: %s"\n' "${DTRACK_API_KEY}" > "${CURL_CONF}" )

json() {   # json <file> <python expression on d>  -> prints the value, empty if missing
  python3 -I -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
try: v=eval(sys.argv[2], {"__builtins__": {}, "len": len}, {"d": d})
except Exception: v=None
print("" if v is None else v)' "$1" "$2"
}

api_get() {   # api_get <path> <out>  -> HTTP status on stdout
  curl -sS -K "${CURL_CONF}" -o "$2" -w '%{http_code}' "${URL}$1"
}

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
IGNOREFILE="${TRIVY_IGNOREFILE:-${ROOT}/.trivyignore.yaml}"
MANIFEST="${ROOT}/src/native/third_party/dependencies.cdx.json"

wait_processed() {   # wait_processed <token>  -> status on stdout (v5: COMPLETED/FAILED; v4: empty; TIMEOUT)
  local deadline=$(( SECONDS + TIMEOUT )) code
  while :; do
    code="$(api_get "/api/v1/event/token/$1" "${WORK}/event.json")" || code=000
    if [ "${code}" = "200" ] && [ "$(json "${WORK}/event.json" 'd.get("processing")')" = "False" ]; then
      json "${WORK}/event.json" 'd.get("status")'; return
    fi
    [ "${SECONDS}" -lt "${deadline}" ] || { echo TIMEOUT; return; }
    sleep 3
  done
}

send_vex() {   # send_vex <sbom> <project uuid>
  local count code token status
  count="$(python3 -I "${ROOT}/ci/scripts/lib/make_vex.py" write "${IGNOREFILE}" "${MANIFEST}" "$1" "${WORK}/vex.json")" || return 1
  [ "${count}" -gt 0 ] || return 0   # no third-party C library in this SBOM, or nothing accepted
  [ -n "$2" ] || { echo "    VEX: no project UUID" >&2; return 1; }
  code="$(curl -sS -K "${CURL_CONF}" -o "${WORK}/vex-resp.json" -w '%{http_code}' -X POST "${URL}/api/v1/vex" \
    --form-string "project=$2" -F "vex=@${WORK}/vex.json;type=application/json")" || code=000
  case "${code}" in
    200) ;;
    403) echo "    VEX refused (403): the service account needs VULNERABILITY_ANALYSIS_UPDATE (docs/dependency-track.md, section 4)" >&2; return 1 ;;
    *)   echo "    VEX refused: HTTP ${code}: $(head -c 500 "${WORK}/vex-resp.json" 2>/dev/null)" >&2; return 1 ;;
  esac
  token="$(json "${WORK}/vex-resp.json" 'd["token"]')"
  [ -n "${token}" ] || { echo "    VEX: no processing token in the response" >&2; return 1; }
  status="$(wait_processed "${token}")"
  case "${status}" in COMPLETED|"") ;; *) echo "    VEX processing ${status} (token ${token})" >&2; return 1 ;; esac
  echo "    VEX: ${count} \"not affected\" statement(s) sent and processed"
}

FAILED=0
for f in "$@"; do
  [ -s "$f" ] || { echo "dtrack-upload.sh: $f missing or empty" >&2; exit 2; }
  [ "$(json "$f" 'd.get("bomFormat")')" = "CycloneDX" ] || { echo "dtrack-upload.sh: $f is not a CycloneDX JSON BOM" >&2; exit 2; }
  suffix="$(basename "$f")"; suffix="${suffix%.cdx.json}"; suffix="${suffix%.json}"; suffix="${suffix#sbom-}"
  name="${BASE}-${suffix}"
  [[ "${name}" =~ ^[A-Za-z0-9._/+-]+$ ]] || { echo "dtrack-upload.sh: unexpected characters in project name from ${f}" >&2; exit 2; }
  comps="$(json "$f" 'len(d.get("components", []))')"
  echo "--> [DTRACK] ${f} (${comps} components) -> project ${name} ${VERSION}"

  # --form-string: a value starting with @ or < is sent as text, never read as a file.
  code="$(curl -sS -K "${CURL_CONF}" -o "${WORK}/upload.json" -w '%{http_code}' -X POST "${URL}/api/v1/bom" \
    --form-string "projectName=${name}" --form-string "projectVersion=${VERSION}" \
    --form-string "autoCreate=true" --form-string "isLatest=true" --form-string "projectTags=${TAGS}" \
    -F "bom=@${f};type=application/json")" || { echo "    upload request failed (is ${URL} reachable?)" >&2; FAILED=1; continue; }
  if [ "${code}" != "200" ]; then
    echo "    upload refused: HTTP ${code}: $(head -c 500 "${WORK}/upload.json")" >&2
    case "${code}" in 401) echo "    401: API key wrong or expired (keys expire: see docs/dependency-track.md)" >&2 ;;
                      403) echo "    403: the service account needs BOM_UPLOAD and PROJECT_CREATION_UPLOAD" >&2 ;; esac
    FAILED=1; continue
  fi
  token="$(json "${WORK}/upload.json" 'd["token"]')"
  uuid="$(json "${WORK}/upload.json" 'd.get("projectUuid")')"
  [ -n "${token}" ] || { echo "    no processing token in the response" >&2; FAILED=1; continue; }

  # Wait until Dependency-Track has processed the BOM (v5 reports PENDING/RUNNING/COMPLETED/FAILED).
  status="$(wait_processed "${token}")"
  case "${status}" in
    COMPLETED|"") ;;   # "" = processing finished on a server that does not report a status (v4)
    *) echo "    processing ${status} (token ${token})" >&2; FAILED=1; continue ;;
  esac

  if [ -z "${uuid}" ]; then   # v4 does not return projectUuid: look it up
    curl -sS -K "${CURL_CONF}" -o "${WORK}/project.json" -G --data-urlencode "name=${name}" \
      --data-urlencode "version=${VERSION}" "${URL}/api/v1/project/lookup" || true
    uuid="$(json "${WORK}/project.json" 'd.get("uuid")')"
  fi
  # Findings at upload time, for the log only. Metrics can lag the upload by a few seconds.
  summary="metrics not computed yet"
  if [ -n "${uuid}" ] && [ "$(api_get "/api/v1/metrics/project/${uuid}/current" "${WORK}/metrics.json")" = "200" ] \
     && [ -n "$(json "${WORK}/metrics.json" 'd.get("critical")')" ]; then
    summary="$(json "${WORK}/metrics.json" '"%s components, findings: critical %s, high %s, medium %s, low %s, unassigned %s" % (d.get("components"), d["critical"], d["high"], d["medium"], d["low"], d.get("unassigned"))')"
  fi
  echo "    processed: ${summary}"
  send_vex "$f" "${uuid}" || FAILED=1   # after the summary: the metrics above still count what the VEX suppresses
  if [ -n "${DD_ENGAGEMENT}" ]; then   # MCO-66: Dependency-Track pushes this version's findings to DefectDojo
    if [ -z "${uuid}" ]; then echo "    DefectDojo link: no project UUID" >&2; FAILED=1
    else
      for prop in "defectdojo.engagementId|${DD_ENGAGEMENT}|STRING" "defectdojo.testTitle|Dependency-Track ${name} ${VERSION}|STRING" \
                  "defectdojo.verified|false|BOOLEAN"; do
        IFS='|' read -r pname pvalue ptype <<< "${prop}"
        printf '{"groupName":"integrations","propertyName":"%s","propertyValue":"%s","propertyType":"%s"}' \
          "${pname}" "${pvalue}" "${ptype}" > "${WORK}/prop.json"   # values checked above: no quotes possible
        code="$(curl -sS -K "${CURL_CONF}" -o "${WORK}/prop-resp.json" -w '%{http_code}' -X PUT \
          -H 'Content-Type: application/json' --data-binary "@${WORK}/prop.json" "${URL}/api/v1/project/${uuid}/property")" || code=000
        case "${code}" in
          201|200) ;;
          409) ;;   # already set by an earlier upload of the same version
          403) echo "    DefectDojo link refused (403): the service account needs PORTFOLIO_MANAGEMENT_CREATE" >&2; FAILED=1 ;;
          *)   echo "    DefectDojo link: HTTP ${code} setting ${prop%%|*}" >&2; FAILED=1 ;;
        esac
      done
      echo "    linked to DefectDojo engagement ${DD_ENGAGEMENT} (test \"Dependency-Track ${name} ${VERSION}\")"
    fi
  fi
  [ -n "${UI}" ] && [ -n "${uuid}" ] && echo "    ${UI}/projects/${uuid}"
done
[ "${FAILED}" -eq 0 ] || { echo "DTRACK UPLOAD FAILED for at least one SBOM" >&2; exit 1; }
echo "--> [DTRACK] $# SBOM(s) uploaded and processed"
