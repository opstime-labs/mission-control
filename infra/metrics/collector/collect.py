"""Collector for the security metrics dashboard (MCO-75).

    collect.py            collect now, then again every COLLECT_INTERVAL_SECONDS
    collect.py --once     collect once; exit 1 if a source failed

Fills the PostgreSQL schema "metrics" (infra/metrics/db/schema.sql) with what DefectDojo does not know:
  nexus    evidence.json out of every release evidence bundle: gate results, outcome, and whether a
           signature file is stored next to it (docs/evidence-bundle.md)
  gitlab   pipelines of main with their jobs, retried ones included, from GitLab's public API
  github   the last 100 pipeline runs of main, from GitHub's public API
  config   the two files in /config: designed coverage, and closures that were not fixes

Every source is read-only and collected on its own, so one that is down does not stop the others.
Everything already stored and unchanged is skipped. Findings are not collected: Grafana reads
those from DefectDojo's tables directly.
"""
import base64
import io
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from datetime import datetime, timezone

import psycopg

CONFIG_DIR = os.environ.get("CONFIG_DIR", "/config")
MAX_BUNDLE = 200 * 1024 * 1024     # a bundle is a few MB: anything huge is refused, not read
MAX_EVIDENCE = 1024 * 1024
MAX_JSON = 20 * 1024 * 1024
BUNDLE_PREFIX = "mission-control-evidence-"
EVIDENCE_PATH = "evidence/evidence.json"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Credentials go to the configured server only."""

    def redirect_request(self, *args):
        return None


TLS = ssl.create_default_context()
if os.environ.get("NEXUS_CACERT"):   # Nexus has a certificate from the homelab CA
    TLS.load_verify_locations(os.environ["NEXUS_CACERT"])
OPENER = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=TLS))


def fetch(url, limit, headers=None):
    with OPENER.open(urllib.request.Request(url, headers=headers or {}), timeout=60) as resp:
        body = resp.read(limit + 1)
    if len(body) > limit:
        raise ValueError(f"answer larger than {limit} bytes")
    return body


def fetch_json(url, headers=None):
    return json.loads(fetch(url, MAX_JSON, headers))


def text(value, limit=300):
    """A short single-line string for the database, whatever the source sent."""
    return " ".join(str("" if value is None else value).replace("\x00", "").split())[:limit]


def link(value):
    """A web link that is safe to show as one, or an empty string."""
    url = text(value, 1000).replace(" ", "%20")
    return url if url.startswith(("https://", "http://")) else ""


# --- Nexus: evidence bundles -------------------------------------------------------------------

def nexus_headers():
    user, password = os.environ.get("NEXUS_USER", ""), os.environ.get("NEXUS_PASSWORD", "")
    if not user:
        return {}
    return {"Authorization": "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()}


def list_bundles(base, headers):
    """Yield every asset of the raw repository whose name looks like an evidence bundle.

    Listed, not searched: newer Nexus versions refuse a search that starts with a wildcard (HTTP 400)."""
    query = {"repository": os.environ.get("NEXUS_REPOSITORY", "raw-hosted")}
    while True:
        page = fetch_json(f"{base}/service/rest/v1/assets?{urllib.parse.urlencode(query)}", headers)
        yield from (a for a in page["items"] if a["path"].rpartition("/")[2].startswith(BUNDLE_PREFIX))
        if not page.get("continuationToken"):
            return
        query["continuationToken"] = page["continuationToken"]


def read_evidence(bundle):
    with zipfile.ZipFile(io.BytesIO(bundle)) as z:
        info = z.getinfo(EVIDENCE_PATH)
        if info.file_size > MAX_EVIDENCE:
            raise ValueError("evidence.json is too large")
        with z.open(info) as f:
            raw = f.read(MAX_EVIDENCE + 1)
    if len(raw) > MAX_EVIDENCE:
        raise ValueError("evidence.json is too large")
    evidence = json.loads(raw)
    if not isinstance(evidence, dict) or not isinstance(evidence.get("gates"), dict):
        raise ValueError("evidence.json has no gates")
    return evidence


def collect_nexus(db):
    base, headers = os.environ["NEXUS_URL"].rstrip("/"), nexus_headers()
    assets = {a["path"].lstrip("/"): a for a in list_bundles(base, headers)}
    zips = {p: a for p, a in assets.items() if p.endswith(".zip")}
    if not zips:
        # An account without the browse privilege gets an empty list, not an error.
        raise ValueError("Nexus lists no evidence bundle (is the account allowed to browse the repository?)")
    known = {r[0]: (r[1], r[2]) for r in db.execute("SELECT asset_path, sha256, signature_stored FROM metrics.release_run"
                                                    " WHERE run_url IS NOT NULL")}
    new, bad = 0, []
    for path, asset in zips.items():
        sha, signed = asset["checksum"]["sha256"], path + ".sha256.sig" in assets
        if known.get(path) == (sha, signed):
            continue
        url = f"{base}/repository/{urllib.parse.quote(asset['repository'])}/{urllib.parse.quote(path)}"
        try:
            ev = read_evidence(fetch(url, MAX_BUNDLE, headers))
        except (ValueError, KeyError, zipfile.BadZipFile, urllib.error.HTTPError) as err:
            print(f"nexus: {path}: {err}", file=sys.stderr)
            bad.append(path)
            continue
        with db.transaction():
            db.execute("DELETE FROM metrics.release_run WHERE asset_path = %s", (path,))
            db.execute("INSERT INTO metrics.release_run VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
                       (path, sha, asset["lastModified"], text(ev.get("ci_tool")), text(ev.get("run_id")),
                        text(ev.get("release_tag")), text(ev.get("commit_full") or ev.get("commit")),
                        text(ev.get("outcome")), signed, link(ev.get("run_url"))))
            for gate, result in ev["gates"].items():
                db.execute("INSERT INTO metrics.gate_result VALUES (%s,%s,%s)", (path, text(gate), text(result)))
        new += 1
    # Rows of bundles that were deleted in Nexus are kept: they are history.
    if bad:
        raise ValueError(f"{len(bad)} of {len(zips)} bundles unreadable, first: {bad[0]}")
    return f"ok: {len(zips)} bundles, {new} new or changed"


# --- GitLab: pipelines and jobs of main ----------------------------------------------------------

def gitlab_pages(url, query):
    page = 1
    while True:
        rows = fetch_json(f"{url}?{urllib.parse.urlencode({**query, 'per_page': 100, 'page': page})}")
        yield from rows
        if len(rows) < 100:
            return
        page += 1


def running_seconds(jobs):
    """Time during which at least one job ran: GitLab's own definition of a pipeline's duration.

    Computed here because asking GitLab for it costs one more request per pipeline."""
    spans = sorted((datetime.fromisoformat(j["started_at"]), datetime.fromisoformat(j["finished_at"]))
                   for j in jobs if j.get("started_at") and j.get("finished_at"))
    total, end = 0.0, None
    for start, finish in spans:
        if end is None or start > end:
            total, end = total + (finish - start).total_seconds(), finish
        elif finish > end:
            total, end = total + (finish - end).total_seconds(), finish
    return round(total) if spans else None


def collect_gitlab(db):
    project = urllib.parse.quote(os.environ["GITLAB_PROJECT"], safe="")
    base = f"{os.environ['GITLAB_API'].rstrip('/')}/projects/{project}/pipelines"
    known = dict(db.execute("SELECT id, updated_at FROM metrics.gitlab_pipeline").fetchall())
    pipelines = [p for p in gitlab_pages(base, {"ref": "main"}) if p["status"] != "skipped"]
    todo = [p for p in pipelines if known.get(p["id"]) != datetime.fromisoformat(p["updated_at"])]
    for done, p in enumerate(todo):   # newest first, as GitLab lists them
        try:
            # Without include_retried, a gate that failed and passed on retry would look clean.
            jobs = list(gitlab_pages(f"{base}/{p['id']}/jobs", {"include_retried": "true"}))
        except urllib.error.HTTPError as err:
            if err.code != 429:
                raise
            # GitLab.com allows 60 requests an hour without a login. The first run needs more than
            # that for the whole history; what is stored stays, and the next run goes on from here.
            return f"ok so far: rate limited by GitLab, {len(todo) - done} of {len(pipelines)} pipelines left for the next runs"
        with db.transaction():
            db.execute("DELETE FROM metrics.gitlab_pipeline WHERE id = %s", (p["id"],))
            db.execute("INSERT INTO metrics.gitlab_pipeline VALUES (%s,%s,%s,%s,%s,%s,%s)",
                       (p["id"], p["iid"], text(p["status"]), p["created_at"], p["updated_at"],
                        running_seconds(jobs), text(p["web_url"])))
            for j in jobs:
                db.execute("INSERT INTO metrics.gitlab_job VALUES (%s,%s,%s,%s,%s,%s,%s,%s)",
                           (j["id"], p["id"], text(j["name"]), text(j["stage"]), text(j["status"]),
                            bool(j["allow_failure"]), j["created_at"], text(j["web_url"])))
    return f"ok: {len(pipelines)} pipelines, {len(todo)} new or changed"


# --- GitHub: pipeline runs of main -----------------------------------------------------------------

def review_rejected(base, run):
    """True if this failed run stopped because a person rejected its release review (MCO-76).

    GitHub calls such a run failed. After a re-run the old answer still stands in the review history and
    says nothing about the new attempt, so only first attempts count."""
    if run["conclusion"] != "failure" or run.get("run_attempt") != 1:
        return False
    try:
        reviews = fetch_json(f"{base}/actions/runs/{run['id']}/approvals")
    except urllib.error.HTTPError as err:   # refused or rate limited: "failed" is still true
        print(f"github: reviews of run #{run['run_number']} not read: HTTP {err.code}", file=sys.stderr, flush=True)
        return False
    return any(review["state"] == "rejected" for review in reviews)


def collect_github(db):
    base = f"{os.environ['GITHUB_API'].rstrip('/')}/repos/{os.environ['GITHUB_REPOSITORY']}"
    workflow = urllib.parse.quote(os.environ.get("GITHUB_WORKFLOW_FILE", "mission-control-ci-cd.yml"), safe="")
    # One request, and one more if the newest run failed. A pull request from a fork can also have a branch called main: left out.
    page = fetch_json(f"{base}/actions/workflows/{workflow}/runs?branch=main&exclude_pull_requests=true&per_page=100")
    runs = [r for r in page["workflow_runs"] if r["event"] != "pull_request"]
    newest = max(runs, key=lambda r: r["run_started_at"], default=None)   # the only one the dashboard names
    if newest and review_rejected(base, newest):
        newest["conclusion"] = "review rejected"
    with db.transaction():
        db.execute("DELETE FROM metrics.github_run")
        for r in runs:
            db.execute("INSERT INTO metrics.github_run VALUES (%s,%s,%s,%s,%s)",
                       (r["id"], r["run_number"], text(r["conclusion"] or r["status"]), r["run_started_at"],
                        link(r["html_url"])))
    return f"ok: {len(runs)} runs"


# --- Config files ----------------------------------------------------------------------------------

def load(name):
    with open(os.path.join(CONFIG_DIR, name), encoding="utf-8") as f:
        return json.load(f)


def collect_config(db):
    coverage, exclusions = load("coverage.json"), load("mttr-exclusions.json")["exclusions"]
    for x in exclusions:
        if not x["reason"].strip():
            raise ValueError(f"exclusion {x['id']} has no reason")
        if datetime.fromisoformat(x["closed_from"]) >= datetime.fromisoformat(x["closed_to"]):
            raise ValueError(f"exclusion {x['id']}: closed_from is not before closed_to")
    with db.transaction():
        db.execute("DELETE FROM metrics.coverage_design")
        db.execute("DELETE FROM metrics.expected_report")
        db.execute("DELETE FROM metrics.mttr_exclusion")
        for position, row in enumerate(coverage["controls"]):
            for tool, state in row.items():
                if tool != "control":
                    db.execute("INSERT INTO metrics.coverage_design VALUES (%s,%s,%s,%s)",
                               (position, row["control"], tool, state))
        for row in coverage["expected_reports"]:
            for tool in row["ci_tools"]:
                db.execute("INSERT INTO metrics.expected_report VALUES (%s,%s)", (row["test_title"], tool))
        for x in exclusions:
            db.execute("INSERT INTO metrics.mttr_exclusion VALUES (%s,%s,%s,%s,%s,%s)",
                       (x["id"], x["test_title_like"], x["closed_from"], x["closed_to"], x["reason"],
                        x.get("ci_tool")))
    return f"ok: {len(coverage['expected_reports'])} scanner reports, {len(exclusions)} exclusions"


# --- Main ---------------------------------------------------------------------------------------------

SOURCES = {"config": collect_config, "nexus": collect_nexus, "gitlab": collect_gitlab, "github": collect_github}


def collect():
    failed = False
    with psycopg.connect(host=os.environ["METRICS_DB_HOST"], port=os.environ.get("METRICS_DB_PORT", "5432"),
                         dbname=os.environ["METRICS_DB_NAME"], user=os.environ["METRICS_DB_USER"],
                         password=os.environ["METRICS_DB_PASSWORD"], connect_timeout=10, autocommit=True) as db:
        for source, run in SOURCES.items():
            now = datetime.now(timezone.utc)
            try:
                message, success = run(db), now
            except psycopg.OperationalError:
                raise
            except Exception as err:   # one bad source must not stop the others
                message, success, failed = text(f"FAILED: {type(err).__name__}: {err}"), None, True
            print(f"{now:%Y-%m-%dT%H:%M:%SZ} {source}: {message}", flush=True)
            db.execute("""INSERT INTO metrics.collector_run VALUES (%s,%s,%s,%s)
                          ON CONFLICT (source) DO UPDATE SET last_attempt = excluded.last_attempt,
                            last_success = coalesce(excluded.last_success, collector_run.last_success),
                            message = excluded.message""", (source, now, success, message))
    return not failed


def main():
    if sys.argv[1:] == ["--once"]:
        sys.exit(0 if collect() else 1)
    if sys.argv[1:]:
        sys.exit("usage: collect.py [--once]")
    interval = max(60, int(os.environ.get("COLLECT_INTERVAL_SECONDS", "900")))
    while True:
        try:
            collect()
        except psycopg.OperationalError as err:   # database restarting: try again next time
            print(f"database: {text(err)}", file=sys.stderr, flush=True)
        time.sleep(interval)


if __name__ == "__main__":
    main()
