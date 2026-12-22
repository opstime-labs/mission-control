#!/usr/bin/env bash
# One-time link: Dependency-Track pushes its findings to DefectDojo (MCO-66). Run on the homelab
# host once both stacks are up (infra/dependency-track, infra/defectdojo). Idempotent; running it
# again rotates the DefectDojo key that Dependency-Track uses. docs/defectdojo.md, section 5.
#
#   infra/dependency-track/link-defectdojo.sh
#
# DefectDojo side (admin password prompted):
#   engagement "Dependency-Track (continuous)" (CI/CD) in product mission-control
#   user dependency-track (not staff), authorized on mission-control only; a new API key for it
# Dependency-Track side (admin password prompted):
#   secret DEFECTDOJO_API_KEY holding that key (Dependency-Track 5 keeps integration keys as
#   encrypted secrets; the key never leaves this script's memory and the secret store)
#   integrations: DefectDojo enabled, URL, API key = that secret, reimport on
#   CI service account ci-pipeline: + PORTFOLIO_MANAGEMENT_CREATE, so dtrack-upload.sh can link each
#   NEW release's projects (project properties) itself
#   every existing project tagged mission-control: properties defectdojo.engagementId and
#   defectdojo.testTitle ("Dependency-Track <project> <version>": one DefectDojo test per release),
#   defectdojo.verified false (Dependency-Track's default is verified, which would file every finding
#   in Jira when the Jira link, infra/defectdojo/setup-jira.sh, is on)
# Prints the engagement id: set it as the plain CI variable DTRACK_DEFECTDOJO_ENGAGEMENT_ID.
#
# Env (defaults fit the homelab):
#   DEFECTDOJO_LOCAL_URL  http://localhost:8092    DefectDojo as this host reaches it
#   DTRACK_LOCAL_URL      http://localhost:8091    Dependency-Track API as this host reaches it
#   DEFECTDOJO_URL_FOR_DTRACK  http://defectdojo.homelab.local:8092   DefectDojo as the Dependency-Track
#                         container reaches it (extra_hosts in infra/dependency-track/compose.yml)
set -euo pipefail
DD="${DEFECTDOJO_LOCAL_URL:-http://localhost:8092}"
DT="${DTRACK_LOCAL_URL:-http://localhost:8091}"
DD_FOR_DT="${DEFECTDOJO_URL_FOR_DTRACK:-http://defectdojo.homelab.local:8092}"
PRODUCT="${DEFECTDOJO_PRODUCT:-mission-control}"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
umask 077

read -rsp "DefectDojo admin password: " PW; echo; printf '%s' "${PW}" > "${WORK}/dd-pw"
read -rsp "Dependency-Track admin password: " PW; echo; printf '%s' "${PW}" > "${WORK}/dt-pw"; unset PW

# 1. DefectDojo: engagement + user (REST). The key is made inside dd-uwsgi (see setup-ci.sh).
python3 -I - "${DD}" "${PRODUCT}" "${WORK}" <<'PY'
import datetime, json, secrets, sys, urllib.error, urllib.parse, urllib.request
dd, product, work = sys.argv[1:]
def call(method, path, body=None, token=None):
    req = urllib.request.Request(dd + path, data=json.dumps(body).encode() if body is not None else None, method=method)
    req.add_header("Content-Type", "application/json")
    if token: req.add_header("Authorization", "Token " + token)
    try:
        with urllib.request.urlopen(req, timeout=30) as r: return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"DefectDojo {method} {path}: HTTP {e.code}: {e.read()[:300].decode(errors='replace')}")
def first(path, token, **q):
    r = call("GET", path + "?" + urllib.parse.urlencode(q), token=token)["results"]; return r[0] if r else None
admin = call("POST", "/api/v2/api-token-auth/", {"username": "admin", "password": open(work + "/dd-pw").read()})["token"]
prod = first("/api/v2/products/", admin, name=product) or sys.exit(f"No product {product}: run infra/defectdojo/setup-ci.sh first")
name = "Dependency-Track (continuous)"
today = datetime.date.today()
eng = first("/api/v2/engagements/", admin, product=prod["id"], name=name) or call("POST", "/api/v2/engagements/", {
    "name": name, "product": prod["id"], "engagement_type": "CI/CD", "status": "In Progress",
    "target_start": str(today), "target_end": str(today.replace(year=today.year + 10)),
    "description": "Findings pushed by Dependency-Track: one test per release and platform, re-checked against new advisories"}, admin)
user = first("/api/v2/users/", admin, username="dependency-track") or call("POST", "/api/v2/users/", {
    "username": "dependency-track", "password": secrets.token_urlsafe(32) + "!Aa1", "is_active": True,
    "email": "dependency-track@defectdojo.homelab.local", "is_staff": False, "is_superuser": False,
    "first_name": "Dependency", "last_name": "Track"}, admin)
ids = sorted(set(prod.get("authorized_users") or []) | {user["id"]})
call("PATCH", f"/api/v2/products/{prod['id']}/", {"authorized_users": ids}, admin)
open(work + "/engagement", "w").write(str(eng["id"]))
print(f"DefectDojo: engagement '{name}' (id {eng['id']}), user dependency-track authorized on {product}")
PY
ENGAGEMENT_ID="$(cat "${WORK}/engagement")"
out="$(${DOCKER:-docker} exec dd-uwsgi python manage.py drf_create_token -r dependency-track 2> "${WORK}/err")" \
  || { cat "${WORK}/err" >&2; echo "docker exec dd-uwsgi failed (is DefectDojo up? run on the homelab host)" >&2; exit 1; }
printf '%s\n' "${out}" | sed -n 's/^Generated token \([0-9a-f]*\) for user .*/\1/p' > "${WORK}/dd-key"
[ -s "${WORK}/dd-key" ] || { echo "Could not create the DefectDojo key for dependency-track" >&2; exit 1; }

# 2. Dependency-Track: secret, integration settings, CI permission, existing projects.
python3 -I - "${DT}" "${DD_FOR_DT}" "${ENGAGEMENT_ID}" "${WORK}" <<'PY'
import json, sys, urllib.error, urllib.parse, urllib.request
dt, dd_for_dt, eid, work = sys.argv[1:]
def call(method, path, body=None, jwt=None, form=None, ok=()):
    data = urllib.parse.urlencode(form).encode() if form else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(dt + path, data=data, method=method)
    req.add_header("Content-Type", "application/x-www-form-urlencoded" if form else "application/json")
    if jwt: req.add_header("Authorization", "Bearer " + jwt)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read(); return json.loads(raw) if raw[:1] in (b"{", b"[") else raw.decode()
    except urllib.error.HTTPError as e:
        if e.code in ok: return None
        sys.exit(f"Dependency-Track {method} {path}: HTTP {e.code}: {e.read()[:300].decode(errors='replace')}")
jwt = call("POST", "/api/v1/user/login", form={"username": "admin", "password": open(work + "/dt-pw").read()})
key = open(work + "/dd-key").read().strip()
secret = "DEFECTDOJO_API_KEY"
if call("POST", "/api/v2/secrets", {"name": secret, "value": key, "description": "DefectDojo key of user dependency-track (MCO-66)"}, jwt, ok=(409,)) is None:
    call("PATCH", f"/api/v2/secrets/{secret}", {"value": key}, jwt)   # exists: rotate (PATCH; PUT is 405)
call("POST", "/api/v1/configProperty/aggregate", [
    {"groupName": "integrations", "propertyName": "defectdojo.enabled", "propertyValue": "true"},
    {"groupName": "integrations", "propertyName": "defectdojo.url", "propertyValue": dd_for_dt},
    {"groupName": "integrations", "propertyName": "defectdojo.apiKey", "propertyValue": secret},
    {"groupName": "integrations", "propertyName": "defectdojo.reimport.enabled", "propertyValue": "true"}], jwt)
print(f"Dependency-Track: DefectDojo integration on ({dd_for_dt}, key in secret {secret}, reimport)")
call("POST", "/api/v1/permission/PORTFOLIO_MANAGEMENT_CREATE/user/svc:ci-pipeline", jwt=jwt, ok=(304, 404))
print("Dependency-Track: svc:ci-pipeline may add project properties (links new releases from CI)")
n = 0
for p in call("GET", "/api/v1/project/tag/mission-control?pageSize=1000", jwt=jwt) or []:
    for name, value, ptype in (("defectdojo.engagementId", eid, "STRING"),
                               ("defectdojo.testTitle", f"Dependency-Track {p['name']} {p.get('version') or ''}".strip(), "STRING"),
                               ("defectdojo.verified", "false", "BOOLEAN")):   # unverified, like CI: triage files Jira issues
        prop = {"groupName": "integrations", "propertyName": name, "propertyValue": value, "propertyType": ptype}
        if call("PUT", f"/api/v1/project/{p['uuid']}/property", prop, jwt, ok=(409,)) is None:
            call("POST", f"/api/v1/project/{p['uuid']}/property", prop, jwt)
    n += 1
print(f"Dependency-Track: {n} existing project version(s) tagged mission-control linked to engagement {eid}")
PY
echo
echo "Set the plain (not secret) CI variable DTRACK_DEFECTDOJO_ENGAGEMENT_ID=${ENGAGEMENT_ID}"
echo "Dependency-Track pushes on its schedule (DTRACK_DEFECTDOJO_CRON, default 15 minutes past each hour)."
