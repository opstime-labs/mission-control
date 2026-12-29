#!/usr/bin/env python3
"""Convert a C report from native-static-analysis.sh to SARIF 2.1.0 for DefectDojo (MCO-66):
clang-tidy.txt and gcc-analyzer.txt (compiler-style text) for its SARIF parser, and cppcheck.xml
for its Cppcheck parser, which reads SARIF only (cppcheck 2.13 in Ubuntu noble cannot write SARIF;
--output-format=sarif came later).

    python3 -I diag-to-sarif.py <report.txt|cppcheck.xml> <out.sarif> <tool name>

cppcheck.xml: every <error> with its first <location>, cppcheck's own severity (error, warning;
style, performance, portability and information as note) and its cwe attribute.

Reads the finding lines `file:line:col: warning|error: message [check] [-Wflag]` and skips the
notes, source excerpts and analyzer event paths that follow them (they stay in the .txt report in
the evidence bundle). Our gate builds with -Werror / --warnings-as-errors, which turns every
warning into "error": those are reported as warning level, so DefectDojo's severity follows the
tool's own warning, not the gate's promotion. A CWE id in the line (gcc: [CWE-401], clang-tidy:
"... CWE-119") becomes a rule tag in the form DefectDojo reads (external/cwe/cwe-<n>).
Absolute paths (clang-tidy prints them) are cut back to the repository path from the report's
"# files:" header. Header lines give the tool version. An empty report gives a valid SARIF file
with no results: DefectDojo then closes the test's old findings.
"""
import json
import re
import sys
import xml.etree.ElementTree as ET

LINE = re.compile(r"^(?P<file>[^\s:][^:]*):(?P<line>\d+):(?P<col>\d+): (?P<level>warning|error): (?P<msg>.*)$")
TRAIL = re.compile(r"\s*\[([^\[\]]+)\]$")
CWE = re.compile(r"\bCWE-(\d+)\b")


def result(rule_id, level, msg, path, line, col):
    region = {"startLine": max(int(line), 1)}
    if int(col or 0) > 0:
        region["startColumn"] = int(col)
    return {"ruleId": rule_id, "level": level, "message": {"text": msg},
            "locations": [{"physicalLocation": {"artifactLocation": {"uri": path}, "region": region}}]}


def add_rule(rules, rule_id, cwes):
    rule = rules.setdefault(rule_id, {"id": rule_id, "properties": {"tags": []}})
    for n in cwes:
        tag = "external/cwe/cwe-" + n
        if tag not in rule["properties"]["tags"]:
            rule["properties"]["tags"].append(tag)


def from_cppcheck_xml(src):
    # Our own report from our own cppcheck run, not data from elsewhere. Accepted for GitLab SAST too (MCO-77).
    root = ET.parse(src).getroot()   # noqa: S314  # nosemgrep: bandit.B314
    ver = root.find("cppcheck")
    version, results, rules = (ver.get("version", "") if ver is not None else ""), [], {}
    levels = {"error": "error", "warning": "warning"}
    for e in root.iter("error"):
        loc = e.find("location")
        if loc is None:
            continue   # whole-program notes (e.g. checkersReport) have no place in the code
        cwe = e.get("cwe")
        add_rule(rules, e.get("id", "cppcheck"), [cwe] if cwe and cwe != "0" else [])
        results.append(result(e.get("id", "cppcheck"), levels.get(e.get("severity"), "note"),
                              e.get("verbose") or e.get("msg", ""), loc.get("file", ""),
                              loc.get("line", 1), loc.get("column", 0)))
    return version, results, rules


def from_text(src, tool):
    version, files, results, rules = "", [], [], {}
    for raw in open(src, encoding="utf-8", errors="replace"):
        line = raw.rstrip("\n")
        if line.startswith("# tool:"):
            version = line.split(":", 1)[1].strip()
        elif line.startswith("# files:"):
            files = line.split(":", 1)[1].split()
        m = LINE.match(line)
        if not m:
            continue
        msg, tags, check, promoted = m.group("msg"), [], None, False
        while True:   # trailing [..] groups: check names, -W flags, [CWE-n]
            t = TRAIL.search(msg)
            if not t:
                break
            msg = msg[: t.start()]
            for part in t.group(1).split(","):
                part = part.strip()
                if part == "-warnings-as-errors":   # clang-tidy --warnings-as-errors
                    promoted = True
                    continue
                if part.startswith("-Werror="):          # gcc -Werror
                    promoted, part = True, "-W" + part[len("-Werror="):]
                if CWE.fullmatch(part):
                    tags.append(part)
                elif check is None:
                    check = part.rstrip("=")
        tags += ["CWE-" + n for n in CWE.findall(msg)]
        msg = msg.strip()
        check = check or tool
        path = m.group("file")
        if path.startswith("/"):
            path = next((f for f in files if path.endswith("/" + f)), path.lstrip("/"))
        add_rule(rules, check, sorted({t.split("-")[1] for t in tags}, key=int))
        # -Werror / --warnings-as-errors promote every warning: report the tool's own level.
        results.append(result(check, "warning" if promoted else m.group("level"), msg, path,
                              m.group("line"), m.group("col")))
    return version, results, rules


def main(src, out, tool):
    if src.endswith(".xml"):
        version, results, rules = from_cppcheck_xml(src)
    else:
        version, results, rules = from_text(src, tool)
    sarif = {
        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
        "version": "2.1.0",
        "runs": [{"tool": {"driver": {"name": tool, "version": version, "rules": list(rules.values())}},
                  "results": results}],
    }
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(sarif, fh, indent=1)
    return len(results)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit("usage: diag-to-sarif.py <report.txt|cppcheck.xml> <out.sarif> <tool name>")
    print(main(*sys.argv[1:]))
