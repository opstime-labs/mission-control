#!/usr/bin/env python3
"""Write evidence/index.html: a one-page view of a release evidence bundle (MCO-65 phase 1).

    evidence_index.py <evidence dir> <missing.tsv> <signing text> [<summary.md>]

<evidence dir> is the bundle's staging folder (evidence.json, reports/, raw-release/).
<missing.tsv>  one line per missing item: "<path>\t<reason>".
The page shows the run (CI tool, run link, Jira key, full SHA, image digest, outcome), the pipeline
gates from evidence.json, and every report folder: its files as relative links, its gate file if it
has one, or why it is missing. Open it after unzipping the bundle.
With <summary.md>, the same content is also written as GitHub-flavoured Markdown (no links into
the bundle), for a CI run page such as the GitHub Actions job summary.

Everything from the bundle is HTML-escaped and the page loads nothing: a CSP meta tag allows no
scripts and no network, so a crafted file name in a report cannot run code in an auditor's browser.
"""
import html
import json
import os
import sys
from urllib.parse import quote

STATUS_CLASS = {"PASSED": "pass", "FAILED": "fail", "CANCELLED": "fail", "DEGRADED": "warn"}
GATE_LABELS = [
    ("build_test_sast", "Build, unit tests, SonarQube SAST"),
    ("trivy", "Trivy image scan (candidate + pushed digest)"),
    ("raw_release", "Raw release published and signed"),
    ("image_push", "Image pushed as candidate"),
    ("sign_and_promote", "Image signed in Vault, tags promoted"),
    ("verify_before_deploy", "Signatures verified before deploy"),
    ("deploy", "Deployed to SIL node"),
    ("health_and_zap", "Health probe + ZAP API scan"),
]


def e(value):
    return html.escape(str(value), quote=True)


def link(rel):
    return f'<a href="{e(quote(rel))}">{e(os.path.basename(rel))}</a>'


def status_cell(status):
    status = status or "NOT RUN"
    cls = STATUS_CLASS.get(status.split(" ")[0], "none")
    return f'<td class="{cls}">{e(status)}</td>'


def md(value):
    """Plain text for a Markdown table cell: no HTML, no pipes, no code spans, one line."""
    text = str(value).replace("\n", " ").replace("`", "'").replace("|", "\\|")
    return html.escape(text, quote=False)


def write_markdown(path, ev, gates, report_rows, signing):
    lines = [
        f"## Release evidence: {md(ev.get('release_tag', '?'))} ({md(ev.get('outcome', '?'))})",
        "",
        "| Field | Value |", "| --- | --- |",
        f"| Run | {md(ev.get('ci_tool', '?'))} run #{md(ev.get('run_id', '?'))} on {md(ev.get('branch', '?'))} |",
        f"| Jira | {md(ev.get('jira_issue', '') or 'none')} |",
        f"| Commit | {md(ev.get('commit_full', '') or ev.get('commit', ''))} |",
        f"| Image | {md(ev.get('image_ref', '') or 'none')} |",
        f"| Signature | {md(signing)} |",
        "",
        "| Gate | Result |", "| --- | --- |",
    ]
    lines += [f"| {md(label)} | {md(gates.get(key, '') or 'NOT RUN')} |" for key, label in GATE_LABELS]
    lines += ["", "| Report | Status |", "| --- | --- |"]
    lines += [f"| {md(name)} | {md(status)} |" for name, status in report_rows]
    lines += ["", ("Present means the job left a report; pass or fail is the gate result above. "
                   "The full page is evidence/index.html in the signed bundle.")]
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def files_under(base, sub):
    root = os.path.join(base, sub)
    out = []
    for d, _, names in os.walk(root):
        out += [os.path.relpath(os.path.join(d, n), base) for n in names]
    return sorted(out)


def main():
    base, missing_tsv, signing = sys.argv[1], sys.argv[2], sys.argv[3]
    with open(os.path.join(base, "evidence.json"), encoding="utf-8") as f:
        ev = json.load(f)
    missing = {}
    with open(missing_tsv, encoding="utf-8") as f:
        for line in f:
            if "\t" in line:
                path, reason = line.rstrip("\n").split("\t", 1)
                missing[path] = reason
    gates = ev.get("gates", {})
    run = e(f"{ev.get('ci_tool', '?')} run #{ev.get('run_id', '?')}")
    run_url = ev.get("run_url", "")
    if run_url.startswith(("https://", "http://")):
        run = f'<a href="{e(run_url)}">{run}</a>'

    rows = "".join(f"<tr><td>{e(label)}</td>{status_cell(gates.get(key, ''))}</tr>" for key, label in GATE_LABELS)

    report_dir = os.path.join(base, "reports")
    names = sorted(set(os.listdir(report_dir) if os.path.isdir(report_dir) else [])
                   | {p.split("/", 1)[1] for p in missing if p.startswith("reports/")}, key=str.lower)
    reports = []
    report_rows = []
    for name in names:
        files = files_under(base, f"reports/{name}")
        if files:
            gate = [f for f in files if f.endswith("gate.txt")]
            gate_html = " ".join(link(g) for g in gate) or "&mdash;"
            listing = " ".join(link(f) for f in files)
            reports.append(f'<tr><td>{e(name)}</td><td class="pass">present ({len(files)})</td>'
                           f"<td>{gate_html}</td><td>{listing}</td></tr>")
            report_rows.append((name, f"present ({len(files)} files)"))
        else:
            reason = missing.get(f"reports/{name}", "not present")
            reports.append(f'<tr><td>{e(name)}</td><td class="none">missing</td><td>&mdash;</td><td>{e(reason)}</td></tr>')
            report_rows.append((name, f"missing: {reason}"))

    raw = files_under(base, "raw-release")
    raw_missing = [f"{e(p)}: {e(r)}" for p, r in sorted(missing.items()) if p.startswith("raw-release")]
    raw_html = " ".join(link(f) for f in raw) or "none"
    if raw_missing:
        raw_html += "<br><small>Missing: " + "<br>".join(raw_missing) + "</small>"

    page = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>Evidence {e(ev.get('release_tag', ''))}</title>
<style>
body{{font:14px/1.45 system-ui,sans-serif;margin:2rem;color:#1d1d1f;max-width:70rem}}
h1{{font-size:1.4rem}} h2{{font-size:1.1rem;margin-top:1.8rem}}
table{{border-collapse:collapse;width:100%}} td,th{{border:1px solid #ccc;padding:.35rem .5rem;text-align:left;vertical-align:top}}
th{{background:#f2f2f2}} code{{font-size:.9em}} a{{margin-right:.6rem}}
.pass{{background:#caecc8}} .fail{{background:#f9bebe}} .warn{{background:#f9dca4}} .none{{background:#e0e0e0}}
</style></head><body>
<h1>Release evidence: {e(ev.get('release_tag', '?'))} &mdash; {e(ev.get('outcome', '?'))}</h1>
<table>
<tr><th>Run</th><td>{run} on {e(ev.get('branch', '?'))}</td></tr>
<tr><th>Jira</th><td>{e(ev.get('jira_issue', '') or 'none')}</td></tr>
<tr><th>Commit</th><td><code>{e(ev.get('commit_full', '') or ev.get('commit', ''))}</code></td></tr>
<tr><th>Image</th><td><code>{e(ev.get('image_ref', '') or 'none')}</code></td></tr>
<tr><th>Raw release</th><td><code>{e(ev.get('raw_artifact_url', '') or 'none')}</code></td></tr>
<tr><th>Signature</th><td>{e(signing)}</td></tr>
</table>
<h2>Pipeline gates</h2>
<table><tr><th>Gate</th><th>Result</th></tr>{rows}</table>
<h2>Reports</h2>
<p>Present means the job left a report; whether it passed is the gate result above or the report's gate file.</p>
<table><tr><th>Report</th><th>Status</th><th>Gate file</th><th>Files</th></tr>{''.join(reports)}</table>
<h2>Raw release (from Nexus)</h2>
<p>{raw_html}</p>
<h2>Integrity</h2>
<p>{link('MANIFEST.txt')} {link('SHA256SUMS')} {link('evidence.json')}. This page is itself listed in SHA256SUMS.
Check the bundle with <code>verify-evidence-bundle.sh</code> before trusting anything here.</p>
</body></html>
"""
    with open(os.path.join(base, "index.html"), "w", encoding="utf-8") as f:
        f.write(page)
    if len(sys.argv) > 4:
        write_markdown(sys.argv[4], ev, gates, report_rows, signing)


if __name__ == "__main__":
    main()
