#!/usr/bin/env bash
# DefectDojo -> Jira, one way (MCO-66, phase 1). Run on the homelab host once DefectDojo is up and
# the Jira project exists. Idempotent: run it again to change a setting or rotate the Jira token.
# docs/defectdojo.md, section 8.
#
#   infra/defectdojo/setup-jira.sh
#
# What it sets in DefectDojo (admin password prompted):
#   System settings: Jira on; Jira web hook OFF (phase 1: nothing in Jira calls DefectDojo).
#   Jira instance "Jira Cloud": URL, Jira user + API token (prompted, never printed, never on argv;
#     DefectDojo keeps it in PLAIN TEXT in its database: use a Jira account that can reach only the
#     findings project, and treat the DefectDojo database and its backups as secret),
#     issue type, severity -> priority, open/close transitions, and "finding_jira_sync" on: a finding
#     that a later scan closes (mitigated) closes its Jira issue; one that comes back reopens it.
#   Product mission-control -> Jira project: push all issues (every ACTIVE and VERIFIED finding gets
#     an issue; CI imports findings unverified, so verifying one in triage is what files it), labels,
#     the CVE id as a label, notes pushed as comments.
# It reads the Jira project first (project, issue type, transitions) and stops if anything is missing.
#
# Env (defaults fit the homelab):
#   DEFECTDOJO_LOCAL_URL  http://localhost:8092          DefectDojo as this host reaches it
#   DEFECTDOJO_PRODUCT    mission-control
#   JIRA_URL              https://cp4learning.atlassian.net   (Jira Cloud site; DefectDojo calls it, so
#                         the DefectDojo containers need outbound HTTPS to it)
#   JIRA_USER             Jira account e-mail (prompted if unset)
#   JIRA_PROJECT_KEY      SEC                             Jira project that gets the findings
#   JIRA_ISSUE_TYPE       Bug
#   JIRA_LABELS           defectdojo,mission-control
#   JIRA_MINIMUM_SEVERITY Info                            Info files everything; e.g. Medium: never file below
#                         it, even if verified. Never empty: DefectDojo 3.6.100 then answers HTTP 500
#                         when it pushes a finding GROUP (it compares the text "S3" with the number 0)
#   JIRA_CLOSE_TRANSITION / JIRA_OPEN_TRANSITION          transition ids; found from an existing issue in
#                         the project when unset (create any issue in it first if it is empty)
set -euo pipefail
export DD="${DEFECTDOJO_LOCAL_URL:-http://localhost:8092}"
export PRODUCT="${DEFECTDOJO_PRODUCT:-mission-control}"
export JIRA_URL="${JIRA_URL:-https://cp4learning.atlassian.net}"
export JIRA_PROJECT_KEY="${JIRA_PROJECT_KEY:-SEC}"
export JIRA_ISSUE_TYPE="${JIRA_ISSUE_TYPE:-Bug}"
export JIRA_LABELS="${JIRA_LABELS:-defectdojo,mission-control}"
export JIRA_MINIMUM_SEVERITY="${JIRA_MINIMUM_SEVERITY:-Info}"
export JIRA_CLOSE_TRANSITION="${JIRA_CLOSE_TRANSITION:-}" JIRA_OPEN_TRANSITION="${JIRA_OPEN_TRANSITION:-}"
[[ "${JIRA_PROJECT_KEY}" =~ ^[A-Z][A-Z0-9_]{1,9}$ ]] || { echo "JIRA_PROJECT_KEY looks wrong: ${JIRA_PROJECT_KEY}" >&2; exit 2; }
case "${JIRA_MINIMUM_SEVERITY}" in Info|Low|Medium|High|Critical) ;; *) echo "JIRA_MINIMUM_SEVERITY: Info, Low, Medium, High or Critical" >&2; exit 2 ;; esac
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
umask 077
export WORK

if [ -z "${JIRA_USER:-}" ]; then read -rp "Jira account e-mail: " JIRA_USER; fi
export JIRA_USER
read -rsp "Jira API token (id.atlassian.com > Security > API tokens): " PW; echo; printf '%s' "${PW}" > "${WORK}/jira-token"
read -rsp "DefectDojo admin password: " PW; echo; printf '%s' "${PW}" > "${WORK}/dd-pw"; unset PW

python3 -I - <<'PY'
import base64, json, os, sys, urllib.error, urllib.parse, urllib.request
E = os.environ
work, dd, jira_url = E["WORK"], E["DD"].rstrip("/"), E["JIRA_URL"].rstrip("/")
key, itype = E["JIRA_PROJECT_KEY"], E["JIRA_ISSUE_TYPE"]
token = open(work + "/jira-token").read().strip()
basic = "Basic " + base64.b64encode(f"{E['JIRA_USER']}:{token}".encode()).decode()

def http(method, url, body=None, headers=None, what=""):
    req = urllib.request.Request(url, data=json.dumps(body).encode() if body is not None else None, method=method)
    req.add_header("Content-Type", "application/json"); req.add_header("Accept", "application/json")
    for k, v in (headers or {}).items(): req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read(); return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        msg = e.read()[:300].decode(errors="replace")
        sys.exit(f"{what or method + ' ' + url.split('?')[0]}: HTTP {e.code}: {msg}")
    except urllib.error.URLError as e:
        sys.exit(f"{what or url}: {e.reason}")

def jira(method, path, body=None, what=""):
    return http(method, jira_url + path, body, {"Authorization": basic}, what)

# 1. Jira: account, project, issue type, transitions (read only).
me = jira("GET", "/rest/api/2/myself", what="Jira login (user e-mail + API token)")
proj = jira("GET", f"/rest/api/2/project/{key}", what=f"Jira project {key} (create it first, or set JIRA_PROJECT_KEY)")
types = [t.get("name") for t in proj.get("issueTypes", [])]
if itype not in types:
    sys.exit(f"Jira project {key} has no issue type '{itype}' (has: {', '.join(types)}); set JIRA_ISSUE_TYPE")
close_t, open_t = E["JIRA_CLOSE_TRANSITION"], E["JIRA_OPEN_TRANSITION"]
if not (close_t and open_t):
    q = urllib.parse.urlencode({"jql": f"project = {key}", "maxResults": 1, "fields": "status"})
    found = (jira("GET", f"/rest/api/3/search/jql?{q}", what="Jira search") or {}).get("issues") or []
    if not found:
        sys.exit(f"Jira project {key} has no issue to read its workflow from: create any issue in it "
                 "(you can delete it afterwards), or set JIRA_CLOSE_TRANSITION and JIRA_OPEN_TRANSITION")
    trans = jira("GET", f"/rest/api/2/issue/{found[0]['key']}/transitions")["transitions"]
    cat = lambda t: ((t.get("to") or {}).get("statusCategory") or {}).get("key")
    done = [t for t in trans if cat(t) == "done"]
    todo = [t for t in trans if cat(t) == "new"] or [t for t in trans if cat(t) == "indeterminate"]
    if not done or not todo:
        sys.exit("Could not tell the close/reopen transitions from " + found[0]["key"] + ": "
                 + ", ".join(f"{t['id']}={t['name']}" for t in trans) + ". Set JIRA_CLOSE_TRANSITION / JIRA_OPEN_TRANSITION")
    close_t, open_t = close_t or done[0]["id"], open_t or todo[0]["id"]
    print(f"Jira: workflow of {key} (from {found[0]['key']}): close = transition {close_t} ({done[0]['name']}), "
          f"reopen = transition {open_t} ({todo[0]['name']})")
print(f"Jira: signed in as {me.get('displayName') or me.get('emailAddress')}, project {key} ({proj.get('name')}), issue type {itype}")

# 2. DefectDojo: system settings, Jira instance, product link.
admin = http("POST", dd + "/api/v2/api-token-auth/", {"username": "admin", "password": open(work + "/dd-pw").read()},
             what="DefectDojo admin login")["token"]
auth = {"Authorization": "Token " + admin}
def ddapi(method, path, body=None): return http(method, dd + path, body, auth, f"DefectDojo {method} {path}")
def first(path, **q):
    r = ddapi("GET", path + "?" + urllib.parse.urlencode(q))["results"]; return r[0] if r else None

ss = ddapi("GET", "/api/v2/system_settings/")["results"][0]
ddapi("PATCH", f"/api/v2/system_settings/{ss['id']}/", {
    "enable_jira": True, "enable_jira_web_hook": False, "jira_minimum_severity": E["JIRA_MINIMUM_SEVERITY"]})
print(f"DefectDojo: Jira on, Jira web hook off (one way), minimum severity {E['JIRA_MINIMUM_SEVERITY']}")

name = "Jira Cloud"
inst = {"configuration_name": name, "url": jira_url, "username": E["JIRA_USER"], "password": token,
        "default_issue_type": itype, "epic_name_id": 0,
        "open_status_key": int(open_t), "close_status_key": int(close_t),
        # DefectDojo severity -> Jira priority (Jira Cloud's default priority names)
        "critical_mapping_severity": "Highest", "high_mapping_severity": "High",
        "medium_mapping_severity": "Medium", "low_mapping_severity": "Low", "info_mapping_severity": "Lowest",
        "finding_text": "Filed by DefectDojo (MCO-66). Triage, risk acceptance and history live in DefectDojo.",
        "finding_jira_sync": True,
        # Phase 2 (web hook) would map these Jira resolutions back; harmless while it is off.
        "accepted_mapping_resolution": "Won't Do", "false_positive_mapping_resolution": "False Positive"}
existing = next((i for i in ddapi("GET", "/api/v2/jira_instances/?limit=100")["results"]
                 if i.get("configuration_name") == name), None)
if existing:
    inst_obj = ddapi("PATCH", f"/api/v2/jira_instances/{existing['id']}/", inst)
else:
    inst_obj = ddapi("POST", "/api/v2/jira_instances/", inst)
print(f"DefectDojo: Jira instance '{name}' (id {inst_obj['id']}) -> {jira_url}, token stored")

prod = first("/api/v2/products/", name=E["PRODUCT"]) or sys.exit(f"No product {E['PRODUCT']}: run infra/defectdojo/setup-ci.sh first")
link = {"jira_instance": inst_obj["id"], "product": prod["id"], "project_key": key, "enabled": True,
        "push_all_issues": True, "jira_labels": E["JIRA_LABELS"].replace(",", " "),
        "add_vulnerability_id_to_jira_label": True, "push_notes": True,
        "enable_engagement_epic_mapping": False}
jp = first("/api/v2/jira_projects/", product=prod["id"])
jp = ddapi("PATCH", f"/api/v2/jira_projects/{jp['id']}/", link) if jp else ddapi("POST", "/api/v2/jira_projects/", link)
print(f"DefectDojo: product {E['PRODUCT']} -> Jira {key}: push all issues (active + verified), labels "
      f"'{link['jira_labels']}' + CVE id, notes as comments")
print()
print("Next: verify a finding in DefectDojo (Edit > Verified); its Jira issue appears in "
      f"{jira_url}/browse/{key}. Findings verified before this run: open them and push once (Jira arrow), or "
      "re-save them.")
PY
