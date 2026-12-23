#!/usr/bin/env bash
# Local test for infra/metrics (MCO-75) with throwaway data: the database grants, the collector and
# every query in the dashboard.
#
#   ci/tests/metrics-dashboard-test.sh     needs bash, docker, openssl, python3
#
# Starts one PostgreSQL container with the DefectDojo tables and columns the dashboard reads (made by
# hand here), and a fake Nexus, GitLab and GitHub on localhost. The collector image is built from
# infra/metrics/collector (needs PyPI), or set METRICS_COLLECTOR_IMAGE to one that is already built.
#
# What this does NOT cover: the real DefectDojo tables, a real Nexus and Grafana's own rendering.
# Those were run by hand (docs/security-metrics.md, section 7).
set -euo pipefail
cd "$(dirname "$0")/../.."
PG_IMAGE="$(sed -n 's/^ *image: \(postgres:.*\)$/\1/p' infra/defectdojo/compose.yml)"
WORK="$(mktemp -d)"; NAME="metrics-test-$$"; PORT="${TEST_METRICS_PORT:-18093}"
export DD_DB_CONTAINER="${NAME}" METRICS_ENV_FILE="${WORK}/env"
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
SRV=""
trap '[ -z "${SRV}" ] || kill "${SRV}" 2>/dev/null || true; docker rm -f "${NAME}" >/dev/null 2>&1 || true; rm -rf "${WORK}"' EXIT

IMAGE="${METRICS_COLLECTOR_IMAGE:-}"
if [ -z "${IMAGE}" ]; then IMAGE=metrics-collector:test; docker build -q -t "${IMAGE}" infra/metrics/collector >/dev/null; fi

docker run -d --name "${NAME}" --network host -e POSTGRES_USER=defectdojo -e POSTGRES_DB=defectdojo \
  -e POSTGRES_PASSWORD=test-only "${PG_IMAGE}" -c port=15439 -c listen_addresses=127.0.0.1 >/dev/null
export PGPORT=15439
sql() { docker exec -i -e PGPORT="${PGPORT}" "${NAME}" psql -X -A -t -q -v ON_ERROR_STOP=1 -U defectdojo -d defectdojo "$@"; }
# setup-db.sh and check.sh call docker exec without the port: a wrapper adds it.
mkdir "${WORK}/bin"; REAL_DOCKER="$(command -v docker)"
# shellcheck disable=SC2016  # $1 and $@ belong to the generated wrapper
printf '#!/bin/sh\n[ "$1" = exec ] && { shift; exec %s exec -e PGPORT=%s "$@"; }\nexec %s "$@"\n' \
  "${REAL_DOCKER}" "${PGPORT}" "${REAL_DOCKER}" > "${WORK}/bin/docker"
chmod +x "${WORK}/bin/docker"; PATH="${WORK}/bin:${PATH}"
for _ in $(seq 1 60); do sql -h 127.0.0.1 -c 'SELECT 1' >/dev/null 2>&1 && break; sleep 0.5; done

# --- DefectDojo's side: three CI engagements worth of findings ---
sql <<'SQL'
CREATE TABLE dojo_product (id int PRIMARY KEY, name text);
CREATE TABLE dojo_engagement (id int PRIMARY KEY, name text, product_id int);
CREATE TABLE dojo_test (id int PRIMARY KEY, title text, engagement_id int, description text);
CREATE TABLE dojo_test_import (id int PRIMARY KEY, test_id int, created timestamptz, import_settings jsonb);
CREATE TABLE dojo_finding (id int PRIMARY KEY, title text, description text, severity varchar(200), date date,
  active bool, is_mitigated bool, mitigated timestamptz, duplicate bool, false_p bool DEFAULT false,
  out_of_scope bool DEFAULT false, risk_accepted bool DEFAULT false, created timestamptz, test_id int);
CREATE TABLE authtoken_token (key text);
CREATE TABLE auth_user (password text);
CREATE TABLE django_session (session_data text);
CREATE TABLE dojo_jira_instance (password text);
CREATE TABLE dojo_system_settings (slack_token text);
INSERT INTO dojo_product VALUES (1,'mission-control'),(2,'other');
INSERT INTO dojo_engagement VALUES (1,'CI GitLab main',1),(2,'CI GitHub main',1),(3,'Dependency-Track (continuous)',1),(4,'CI GitLab main',2),(5,'CI GitLab feature-x',1),(6,'CI Azure DevOps main',1);
INSERT INTO dojo_test VALUES (1,'Trivy image linux/amd64',1),(2,'Trivy licences (NuGet)',1),(3,'gitleaks (git history)',2),
  (4,'Dependency-Track sensor-gateway 1',3),(5,'Trivy image linux/amd64',4),(6,'Trivy image linux/amd64',5),(7,'Trivy image linux/amd64',6);
INSERT INTO dojo_test_import VALUES (1,1,now()),(2,2,now()),(3,3,now() - interval '20 days'),(4,5,now());
INSERT INTO dojo_finding (id,title,severity,date,active,is_mitigated,mitigated,duplicate,created,test_id) VALUES
  (1,'open','High','2026-12-22',true,false,NULL,false,'2026-12-22T00:00Z',1),
  (2,'fixed after 1 day','High','2026-12-22',false,true,'2026-12-23T00:00Z',false,'2026-12-22T00:00Z',1),
  (3,'fixed after 3 days','Low','2026-12-22',false,true,'2026-12-25T00:00Z',false,'2026-12-22T00:00Z',1),
  (4,'digest churn, not a fix','High','2026-12-20',false,true,'2026-12-21T10:00Z',false,'2026-12-20T10:00Z',1),
  (5,'licence filter, not a fix','Low','2026-12-21',false,true,'2026-12-22T15:00Z',false,'2026-12-21T00:00Z',2),
  (6,'copy from another CI tool','High','2026-12-22',false,false,NULL,true,'2026-12-22T00:00Z',3),
  (7,'dependency-track','High','2026-12-22',true,false,NULL,false,'2026-12-22T00:00Z',4),
  (8,'dependency-track, closed','High','2026-12-22',false,true,'2026-12-24T00:00Z',false,'2026-12-22T00:00Z',4),
  (9,'other product','Critical','2026-12-22',true,false,NULL,false,'2026-12-22T00:00Z',5),
  (10,'other branch','Critical','2026-12-22',true,false,NULL,false,'2026-12-22T00:00Z',6),
  (13,'Azure churn, not a fix','High','2026-12-20',false,true,'2026-12-21T14:57Z',false,'2026-12-20T10:00Z',7),
  (14,'GitLab at the same time: a fix','High','2026-12-20',false,true,'2026-12-21T14:57Z',false,'2026-12-20T14:57Z',1),
  (11,'accepted','Medium','2026-12-22',false,false,NULL,false,'2026-12-22T00:00Z',1),
  (12,'false positive','Medium','2026-12-22',false,false,NULL,false,'2026-12-22T00:00Z',1);
UPDATE dojo_finding SET risk_accepted = true WHERE id = 11;
UPDATE dojo_finding SET false_p = true WHERE id = 12;
INSERT INTO authtoken_token VALUES ('secret');
SQL

# --- 1. Setup: twice, and it removes a grant that is too wide ---
infra/metrics/setup-db.sh > "${WORK}/setup.log"
P1="$(sed -n 's/^METRICS_READER_PASSWORD=//p' "${METRICS_ENV_FILE}")"
[ "$(stat -c %a "${METRICS_ENV_FILE}")" = 600 ] || fail ".env is not mode 600"
grep -q "${P1}" "${WORK}/setup.log" && fail "setup-db.sh printed a password"
sql -c 'GRANT SELECT ON ALL TABLES IN SCHEMA public TO grafana_reader' >/dev/null
if infra/metrics/check.sh > "${WORK}/check.log" 2>&1; then fail "check.sh accepted a reader that can read the API keys"; fi
grep -q 'FAIL  API keys: allowed' "${WORK}/check.log" || fail "check.sh did not name the API keys"
infra/metrics/setup-db.sh >/dev/null
[ "$(sed -n 's/^METRICS_READER_PASSWORD=//p' "${METRICS_ENV_FILE}")" = "${P1}" ] || fail "second run changed the password"
infra/metrics/check.sh > "${WORK}/check.log" || { cat "${WORK}/check.log"; fail "check.sh after setup"; }
pass "setup twice, wide grant found by check.sh and removed by setup-db.sh, secrets refused"
infra/metrics/setup-db.sh --rotate >/dev/null
[ "$(sed -n 's/^METRICS_READER_PASSWORD=//p' "${METRICS_ENV_FILE}")" != "${P1}" ] || fail "--rotate kept the password"
WRITER="$(sed -n 's/^METRICS_WRITER_PASSWORD=//p' "${METRICS_ENV_FILE}")"
out="$(docker exec -e PGPASSWORD="${WRITER}" "${NAME}" psql -X -h 127.0.0.1 -U metrics_writer -d defectdojo -c 'SELECT id FROM public.dojo_finding' 2>&1)" \
  && fail "the collector's login can read findings"
[[ "${out}" == *"permission denied"* ]] || fail "collector login: ${out}"
pass "rotation; the collector's login cannot read DefectDojo's tables"

# --- 2. Collector against a fake Nexus and GitLab ---
cat > "${WORK}/fake.py" <<'PY'
import base64, io, json, sys, zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse
port, work = int(sys.argv[1]), sys.argv[2]
AUTH = "Basic " + base64.b64encode(b"reader:nexus-pass").decode()
def bundle(tool, run, **gates):
    g = {k: "PASSED" for k in ("build_test_sast", "trivy", "image_push", "sign_and_promote", "deploy")}
    g.update(gates)
    b = io.BytesIO()
    with zipfile.ZipFile(b, "w") as z:
        z.writestr("evidence/evidence.json", json.dumps({"ci_tool": tool, "run_id": run, "release_tag": run + "-abc",
                   "commit_full": "abc", "run_url": "http://ci.example/a b/" + run if tool != "Jenkins" else "javascript:alert(1)", "outcome": "DEPLOYED AND VERIFIED", "gates": g}))
    return b.getvalue()
N = "sensor-gateway/%s/mission-control-evidence-%s-abc.zip"
FILES = {N % ("gitlab-1", 1): bundle("GitLab", "1"), N % ("gitlab-1", 1) + ".sha256.sig": b"x",
         N % ("azdo-4", 4): bundle("Azure DevOps", "4"),
         N % ("jenkins-2", 2): bundle("Jenkins", "2", sign_and_promote="NOT RUN")}
PIPES = [{"id": 30 - i, "iid": 3 - i, "status": s, "created_at": "2026-12-22T10:00:00.000Z",
          "updated_at": "2026-12-22T11:00:00.000Z", "web_url": "https://gitlab.example/p"} for i, s in enumerate(["success", "skipped", "failed"])]
def job(i, name, status, a, b):
    return {"id": i, "name": name, "stage": "audit", "status": status, "allow_failure": False, "created_at": "2026-12-22T10:00:00Z",
            "started_at": a and f"2026-12-22T10:{a}:00Z", "finished_at": b and f"2026-12-22T10:{b}:00Z", "web_url": "https://gitlab.example/j"}
JOBS = {"30": [job(1, "audit_gate", "failed", "00", "01"), job(2, "audit_gate", "success", "02", "04"), job(3, "scan", "success", "03", "06"), job(4, "rrr", "manual", None, None)],
        "28": [job(5, "audit_gate", "failed", "00", "01")]}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body, kind="application/json"):
        b = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        mode, u = open(work + "/mode").read().strip(), urlparse(self.path)
        q = parse_qs(u.query)
        if u.path.startswith("/gitlab/"):
            if "Authorization" in self.headers: return self.send(400, {"error": "Nexus credentials sent to GitLab"})
            if u.path.endswith("/jobs"):
                pid = u.path.split("/")[-2]
                if mode == "limited" and pid == "28": return self.send(429, {})
                assert q["include_retried"] == ["true"]
                return self.send(200, JOBS[pid])
            return self.send(200, PIPES)
        if u.path == "/github/repos/owner/repo/actions/workflows/mission-control-ci-cd.yml/runs":
            if "Authorization" in self.headers: return self.send(400, {"error": "Nexus credentials sent to GitHub"})
            assert q["branch"] == ["main"]
            def run(n, event, status, conclusion):
                return {"id": n, "run_number": n, "event": event, "status": status, "conclusion": conclusion,
                        "run_started_at": f"2026-12-22T{n}:00:00Z", "html_url": f"https://github.example/{n}"}
            runs = [run(14, "push", "completed", "failure") | {"run_attempt": 2 if mode == "rerun" else 1}] if mode in ("rejected", "gate", "refused", "rerun") else []
            return self.send(200, {"workflow_runs": runs + [run(13, "pull_request", "completed", "failure"),
                             run(12, "push", "waiting", None), run(11, "push", "completed", "success")]})
        if u.path == "/github/repos/owner/repo/actions/runs/14/approvals":
            if "Authorization" in self.headers: return self.send(400, {"error": "Nexus credentials sent to GitHub"})
            if mode == "refused": return self.send(403, {})
            return self.send(200, [{"state": "approved" if mode == "gate" else "rejected"}])
        if self.headers.get("Authorization") != AUTH: return self.send(401, {})
        if u.path == "/service/rest/v1/assets":
            files = {**FILES, "sensor-gateway/gitlab-1/gateway.tar.gz": b"not a bundle"}
            if mode == "bad": files[N % ("azdo-3", 3)] = b"not a zip"
            names = sorted(files); start = int(q.get("continuationToken", ["0"])[0])   # one per page
            nxt = str(start + 1) if start + 1 < len(names) else None
            return self.send(200, {"items": [{"path": "/" + n, "repository": "raw-hosted", "lastModified": "2026-12-22T12:00:00.000+00:00",
                             "checksum": {"sha256": str(hash(n))}} for n in names[start:start + 1]], "continuationToken": nxt})
        path = u.path.removeprefix("/repository/raw-hosted/")
        self.send(200, FILES.get(path, b"not a zip"))
HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
echo limited > "${WORK}/mode"
python3 -I "${WORK}/fake.py" "${PORT}" "${WORK}" & SRV=$!
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null && break; sleep 0.1; done
collect() {   # collect [nexus password]
  docker run --rm --network host --read-only --cap-drop ALL -v "$PWD/infra/metrics/config:/config:ro" \
    -e NO_PROXY=127.0.0.1 -e METRICS_DB_HOST=127.0.0.1 -e METRICS_DB_PORT="${PGPORT}" -e METRICS_DB_NAME=defectdojo \
    -e METRICS_DB_USER=metrics_writer -e METRICS_DB_PASSWORD="${WRITER}" -e NEXUS_URL="http://127.0.0.1:${PORT}" \
    -e NEXUS_USER=reader -e NEXUS_PASSWORD="${1:-nexus-pass}" -e GITLAB_API="http://127.0.0.1:${PORT}/gitlab" \
    -e GITLAB_PROJECT=group/project \
    -e GITHUB_API="http://127.0.0.1:${PORT}/github" -e GITHUB_REPOSITORY=owner/repo "${IMAGE}" --once
}
is() { local got; got="$(sql -c "$2")"; [ "${got}" = "$3" ] || fail "$1: expected '$3', got '${got}'"; }

out="$(collect)" || fail "first run: ${out}"
grep -q '1 of 2 pipelines left' <<< "${out}" || fail "rate limit not reported: ${out}"
is "rate limited: newest pipeline stored" "SELECT string_agg(id::text, ',') FROM metrics.gitlab_pipeline" 30
echo ok > "${WORK}/mode"
out="$(collect)" || fail "second run: ${out}"
grep -q 'ok: 2 pipelines, 1 new' <<< "${out}" || fail "did not go on after the rate limit: ${out}"
is "retried job kept" "SELECT count(*) FROM metrics.gitlab_job WHERE pipeline_id = 30 AND name = 'audit_gate'" 2
is "duration: 1 + 4 minutes, the gap left out" "SELECT duration_s FROM metrics.gitlab_pipeline WHERE id = 30" 300
is "bundles, signature stored or not" "SELECT string_agg(ci_tool || ' ' || signature_stored, ',' ORDER BY ci_tool) FROM metrics.release_run" "Azure DevOps false,GitLab true,Jenkins false"
out="$(collect)"; grep -q '3 bundles, 0 new' <<< "${out}" || fail "unchanged bundles read again: ${out}"
is "latest run per CI tool" "SELECT string_agg(ci_tool || '=' || status || coalesce(run, '') || ' ' || coalesce(url, ''), ',') FROM metrics.latest_runs()" \
  "GitLab=passed#3 https://gitlab.example/p,GitHub=waiting for approval#12 https://github.example/12,Azure DevOps=passed#4 http://ci.example/a%20b/4,Jenkins=passed#2 "
is "GitHub's last passed run" "SELECT last_passed = '2026-12-22T11:00Z' FROM metrics.latest_runs() WHERE ci_tool = 'GitHub'" t
for case in "rejected=review rejected" "gate=failed" "refused=failed" "rerun=failed"; do
  echo "${case%%=*}" > "${WORK}/mode"
  out="$(collect 2>&1)" || fail "GitHub run, ${case%%=*}: ${out}"
  is "failed GitHub run, ${case%%=*}" "SELECT status FROM metrics.latest_runs() WHERE ci_tool = 'GitHub'" "${case#*=}"
done
echo ok > "${WORK}/mode"
pass "a rejected release review on GitHub is not shown as a failed run"
sql -c "UPDATE metrics.release_run SET run_url = NULL WHERE ci_tool = 'GitLab'"
out="$(collect)"; grep -q '3 bundles, 1 new' <<< "${out}" || fail "a bundle stored before run_url existed was not read again: ${out}"
sql -c "DELETE FROM metrics.release_run WHERE ci_tool = 'Jenkins'"
is "a CI tool without a run" "SELECT status FROM metrics.latest_runs() WHERE ci_tool = 'Jenkins'" "no run recorded"
pass "latest run per CI tool: status, link, unsafe link dropped, no run recorded"
pass "collector: paging, retried jobs, duration, signatures, rate limit resumed, nothing read twice"

echo bad > "${WORK}/mode"
if out="$(collect 2>&1)"; then fail "an unreadable bundle was not reported"; fi
grep -q 'azdo-3' <<< "${out}" || fail "unreadable bundle not named: ${out}"
grep -q 'gitlab: ok' <<< "${out}" || fail "one bad source stopped the others: ${out}"
if out="$(collect wrong-pass 2>&1)"; then fail "a wrong Nexus password was not reported"; fi
grep -q 'nexus: FAILED: HTTPError: HTTP Error 401' <<< "${out}" || fail "wrong password: ${out}"
grep -q 'wrong-pass' <<< "${out}" && fail "the password is in the log"
is "last success kept after a failure" "SELECT last_success < last_attempt FROM metrics.collector_run WHERE source = 'nexus'" t
pass "collector: bad bundle and wrong password reported, other sources still collected"

# --- 3. The numbers ---
is "open findings"        "SELECT string_agg(id::text, ',') FROM metrics.findings() WHERE state = 'open' AND source_tool <> 'Dependency-Track'" 1
is "accepted, false positive" "SELECT string_agg(state, ',' ORDER BY id) FROM metrics.findings() WHERE id IN (11, 12)" "accepted,not a finding"
is "duplicates"           "SELECT count(*) FROM metrics.duplicates()" 1
is "fixes and days"       "SELECT string_agg(id || '=' || days_to_fix::int, ',' ORDER BY id) FROM metrics.closures() WHERE excluded_because IS NULL" "2=1,3=3,14=1"
is "closures that were not fixes" "SELECT string_agg(id::text, ',' ORDER BY id) FROM metrics.closures() WHERE excluded_because IS NOT NULL" "4,5,13"
is "last report per tool" "SELECT string_agg(ci_tool, ',') FROM metrics.last_reports() WHERE test_title = 'gitleaks (git history)' AND last_report < now() - interval '8 days'" GitHub
pass "open, accepted, duplicate, excluded and Dependency-Track findings are told apart; MTTR"

# --- 4. Every query in the dashboard, as Grafana's login ---
python3 -I - infra/metrics/grafana/dashboards/security-metrics.json > "${WORK}/panels.sql" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
panels = [q for p in d["panels"] for q in [p, *p.get("panels", [])]]   # a closed row holds its own panels
queries = [t["rawSql"] for p in panels for t in p.get("targets", [])] + [v["query"] for v in d["templating"]["list"] if v["type"] == "query"]
assert len(queries) > 15, len(queries)
print("SET ROLE grafana_reader; SET default_transaction_read_only = on;")
for q in queries:
    q = re.sub(r"\$__timeFilter\((\w+(?:\.\w+)?)\)", r"\1 BETWEEN '2026-12-01' AND '2027-01-31'", q)
    q = q.replace("$__timeFrom()", "'2026-12-01'").replace("$__timeTo()", "'2027-01-31'")
    q = re.sub(r"\$\{(\w+):sqlstring\}", "'High','GitLab','Trivy image linux/amd64'", q)
    assert "$" not in q, q
    print(q + ";")
PY
sql -f - < "${WORK}/panels.sql" >/dev/null || fail "a dashboard query failed"
pass "$(($(wc -l < "${WORK}/panels.sql") - 1)) dashboard queries run as grafana_reader"
if infra/metrics/check.sh > "${WORK}/check.log" 2>&1; then fail "check.sh passed although the last Nexus run failed"; fi
grep -q 'FAIL  collector nexus' "${WORK}/check.log" || fail "check.sh did not name Nexus: $(cat "${WORK}/check.log")"
echo ok > "${WORK}/mode"; collect >/dev/null || fail "last run"
infra/metrics/check.sh >/dev/null || fail "check.sh at the end"
echo "ALL PASSED"
