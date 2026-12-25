#!/usr/bin/env python3
"""Turn GitLab's SAST and Secret Detection reports into JUnit files, so the findings show in the
pipeline's Tests tab (MCO-91). GitLab's own Security tab needs the Ultimate tier.

    python3 -I gitlab-findings-to-junit.py <out dir> sast=<report.json> secrets=<report.json>

Name only the scans that are switched on. One <out dir>/<scan>.xml per scan:
  * each finding is a failed test, "High: <title> (<file>:<line>)";
  * a scan with no findings is one passed test, so "clean" never looks like "did not run";
  * a missing, unreadable or unfinished report is a test ERROR, and the exit code is 1.
Findings do not change the exit code: this is a view, not a gate.

The Tests tab of a public project is public, while GitLab gives the two JSON reports to developers
only. A secret is therefore shown by its rule only: no value, no file, no line. A SAST finding shows
its place; the code it points at is public already.
"""
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

TITLES = {"sast": "GitLab SAST", "secrets": "GitLab Secret Detection"}
TYPES = {"sast": "sast", "secrets": "secret_detection"}
SEVERITIES = ["Critical", "High", "Medium", "Low", "Info", "Unknown"]
NOT_XML = re.compile("[^\t\n\r\u0020-\ud7ff\ue000-\ufffd\U00010000-\U0010ffff]")


def clean(text):
    return NOT_XML.sub("?", str(text))


def load(path, scan):
    """The report's findings; ValueError if it does not prove that the scan finished."""
    try:
        with open(path, encoding="utf-8") as fh:
            report = json.load(fh)
    except FileNotFoundError:
        raise ValueError("no report: the scan job did not run to the end") from None
    except ValueError:   # also bad UTF-8; the parser's message is left out, it can quote the file
        raise ValueError("the report is not valid JSON") from None
    if not isinstance(report, dict) or not isinstance(report.get("vulnerabilities"), list):
        raise ValueError("the report has no list of findings")
    info = report.get("scan") or {}
    if info.get("type") != TYPES[scan]:
        raise ValueError("this is not a %s report" % TYPES[scan])
    if info.get("status") != "success":
        raise ValueError("the scan did not finish with success")
    return report["vulnerabilities"]


def rank(finding):
    sev = finding.get("severity")
    return SEVERITIES.index(sev) if sev in SEVERITIES else len(SEVERITIES)


def describe(finding, scan):
    """(test name, file, details) of one finding."""
    severity = finding.get("severity") or "Unknown"
    ids = finding.get("identifiers") or []
    rule = next((i.get("name") for i in ids if i.get("name")), "unknown rule")
    if scan == "secrets":
        return "%s: possible secret, %s" % (severity, rule), None, (
            "The value and its place are not shown here, because this page can be public.\n"
            "Developers: open gl-secret-detection-report.json in the artifacts of the "
            "secret_detection job.\nIf the secret is real, rotate it first.")
    loc = finding.get("location") or {}
    path, line = loc.get("file") or "unknown file", loc.get("start_line")
    place = "%s:%s" % (path, line) if line else path
    cwes = ", ".join(i["name"] for i in ids if i.get("type") == "cwe" and i.get("name"))
    details = "Place: %s\nSeverity: %s\nRule: %s\n%s\n%s\n\nTriage it in DefectDojo, test \"GitLab SAST (Semgrep)\"." % (
        place, severity, rule, "Weakness: " + cwes if cwes else "", (finding.get("description") or "").strip())
    return "%s: %s (%s)" % (severity, finding.get("name") or rule, place), path, details


def convert(scan, path, out):
    """Write one JUnit file. Returns (number of findings, error text or None)."""
    title = TITLES[scan]
    suite = ET.Element("testsuite", name=title)
    findings, error = [], None
    try:
        findings = sorted(load(path, scan), key=rank)
    except ValueError as exc:
        error = str(exc)
        case = ET.SubElement(suite, "testcase", classname=title, name="Scan report is complete", time="0")
        ET.SubElement(case, "error").text = clean("%s. Nothing is known about findings." % error)
    seen = {}
    for finding in findings:
        name, file, details = describe(finding, scan)
        seen[name] = seen.get(name, 0) + 1
        if seen[name] > 1:   # GitLab keeps one test per name: the second finding would vanish
            name += " #%d" % seen[name]
        case = ET.SubElement(suite, "testcase", classname=title, name=clean(name), time="0")
        if file:
            case.set("file", clean(file))
        ET.SubElement(case, "failure").text = clean(details)
    if not findings and not error:
        ET.SubElement(suite, "testcase", classname=title, name="No findings", time="0")
    suite.set("tests", str(len(suite)))
    suite.set("failures", str(len(findings)))
    suite.set("errors", "1" if error else "0")
    root = ET.Element("testsuites")
    root.append(suite)
    ET.ElementTree(root).write(os.path.join(out, scan + ".xml"), encoding="utf-8", xml_declaration=True)
    return len(findings), error


def main(out, args):
    scans = [a.partition("=") for a in args]
    if not scans or any(s not in TITLES or not p for s, _, p in scans):
        sys.exit("usage: gitlab-findings-to-junit.py <out dir> [sast=<report.json>] [secrets=<report.json>]")
    os.makedirs(out, exist_ok=True)
    failed = False
    for scan, _, path in scans:
        count, error = convert(scan, path, out)
        print("%s: %s" % (TITLES[scan], "ERROR, " + error if error else "%d finding(s)" % count))
        failed = failed or bool(error)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "", sys.argv[2:]))
