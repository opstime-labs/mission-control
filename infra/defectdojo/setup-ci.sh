#!/usr/bin/env bash
# One-time DefectDojo setup for the pipelines (MCO-66). Run on the homelab host after
# `docker compose up -d` (docs/defectdojo.md, section 3). Idempotent: run it again to get a new key.
#
#   infra/defectdojo/setup-ci.sh [base-url]        default http://localhost:8092
#
# Creates, if missing:
#   product type MissionControl, product mission-control
#   user ci-pipeline (not staff, not superuser), an authorized user of that product ONLY:
#     it can import/reimport and create engagements and tests there; it cannot delete, see other
#     products, or change settings. Its password is random and thrown away: it logs in by key only.
# Then prints a NEW ci-pipeline API key ONCE (an older key stops working): store it as the masked
# CI secret DEFECTDOJO_API_KEY. Needs docker access on the host (the key is made inside dd-uwsgi).
# The admin password is prompted (never on argv, never stored).
set -euo pipefail
URL="${1:-http://localhost:8092}"; URL="${URL%/}"
PTYPE="${DEFECTDOJO_PRODUCT_TYPE:-MissionControl}"
PRODUCT="${DEFECTDOJO_PRODUCT:-mission-control}"
CI_USER="${DEFECTDOJO_CI_USER:-ci-pipeline}"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT
umask 077

# Python does the HTTP: secrets stay in its memory, never on a command line or in the environment
# of other processes.
read -rsp "DefectDojo admin password: " PW; echo
printf '%s' "${PW}" > "${WORK}/pw"; unset PW
python3 -I - "${URL}" "${PTYPE}" "${PRODUCT}" "${CI_USER}" "${WORK}/pw" <<'PY'
import json, secrets, sys, urllib.error, urllib.parse, urllib.request
url, ptype, product, ci_user, pw_file = sys.argv[1:]
admin_pw = open(pw_file).read()

def call(method, path, body=None, token=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url + path, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Token " + token)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"{method} {path}: HTTP {e.code}: {e.read()[:300].decode(errors='replace')}")

def first(path, token, **query):
    res = call("GET", path + "?" + urllib.parse.urlencode(query), token=token)["results"]
    return res[0] if res else None

admin = call("POST", "/api/v2/api-token-auth/", {"username": "admin", "password": admin_pw})["token"]

pt = first("/api/v2/product_types/", admin, name=ptype) or \
     call("POST", "/api/v2/product_types/", {"name": ptype, "description": "MissionControl SIL release pipeline"}, admin)
prod = first("/api/v2/products/", admin, name=product) or \
       call("POST", "/api/v2/products/", {"name": product, "prod_type": pt["id"],
            "description": "sensor-gateway API, native sensor HAL, container image and deploy scripts"}, admin)
print(f"product type {pt['name']} (id {pt['id']}), product {prod['name']} (id {prod['id']})")

ci_pw = secrets.token_urlsafe(32) + "!Aa1"   # never stored or shown: key-only account; suffix meets the password rules
user = first("/api/v2/users/", admin, username=ci_user)
if not user:
    user = call("POST", "/api/v2/users/", {"username": ci_user, "password": ci_pw, "is_active": True,
                "email": f"{ci_user}@defectdojo.homelab.local", "is_staff": False, "is_superuser": False,
                "first_name": "CI", "last_name": "pipeline"}, admin)
# Open source DefectDojo 3.x has no per-product roles (RBAC is Pro): access is membership in the
# product's authorized users. A member that is not staff can view, add, edit and import there,
# and cannot delete or see other products.
ids = sorted(set(prod.get("authorized_users") or []) | {user["id"]})
prod = call("PATCH", f"/api/v2/products/{prod['id']}/", {"authorized_users": ids}, admin)
if user["id"] not in (prod.get("authorized_users") or []):
    sys.exit(f"could not add {ci_user} to the authorized users of {product}")
print(f"user {ci_user} (id {user['id']}): authorized on {product} only (not staff, not superuser)")

PY

# The key: DRF's own command inside the running DefectDojo (the API cannot change or read another
# user's password, so a key-only account cannot use api-token-auth). -r replaces any older key:
# running this script again IS the rotation; the old key stops working at once.
out="$(${DOCKER:-docker} exec dd-uwsgi python manage.py drf_create_token -r "${CI_USER}" 2> "${WORK}/err")" \
  || { cat "${WORK}/err" >&2; echo "docker exec dd-uwsgi failed (is the stack up? run on the homelab host)" >&2; exit 1; }
key="$(printf '%s\n' "${out}" | sed -n 's/^Generated token \([0-9a-f]*\) for user .*/\1/p')"
[ -n "${key}" ] || { echo "Could not create the API key (is the stack up? run from the homelab host)" >&2; exit 1; }
echo
echo "CI API key for ${CI_USER} (shown once; store it as the masked secret DEFECTDOJO_API_KEY, then clear the terminal):"
echo "${key}"
