#!/usr/bin/env python3
"""NuGet licence gate (MCO-63). Reads Trivy's licence JSON and ci/licence-policy.json.

    licence_gate.py <trivy.json> <policy.json> <report.txt> <gate.txt>

Trivy (fs --scanners license --list-all-pkgs) reads each package's licence from the .nuspec in
the restored NuGet packages folder. It only understands SPDX expressions: a package that uses the
deprecated licenseUrl (or an embedded licence file) is listed with NO licence and Trivy reports
nothing for it. This gate treats that as UNKNOWN and fails, unless the package+version has a
hand-checked exception in the policy. So a package we cannot read can never pass silently.

Exit 0 = every package allowed; 1 = at least one package failed; 2 = bad input.
"""
import datetime
import json
import os
import re
import sys

TOKEN = re.compile(r"\(|\)|[^\s()]+")


def parse(expr):
    """SPDX expression -> nested tuples: ('OR'|'AND', [...]) or a licence id string.
    'X WITH Y' stays one id (it must be allowed as written)."""
    tokens = TOKEN.findall(expr)
    pos = 0

    def peek():
        return tokens[pos].upper() if pos < len(tokens) else None

    def take():
        nonlocal pos
        pos += 1
        return tokens[pos - 1]

    def term():
        if peek() == "(":
            take()
            node = disjunction()
            if peek() != ")":
                raise ValueError(f"unbalanced parentheses in {expr!r}")
            take()
            return node
        if peek() in (None, ")", "AND", "OR", "WITH"):
            raise ValueError(f"bad licence expression {expr!r}")
        lic = take()
        if peek() == "WITH":
            take()
            lic = f"{lic} WITH {take()}"
        return lic

    def conjunction():
        parts = [term()]
        while peek() == "AND":
            take()
            parts.append(term())
        return parts[0] if len(parts) == 1 else ("AND", parts)

    def disjunction():
        parts = [conjunction()]
        while peek() == "OR":
            take()
            parts.append(conjunction())
        return parts[0] if len(parts) == 1 else ("OR", parts)

    node = disjunction()
    if pos != len(tokens):
        raise ValueError(f"trailing text in licence expression {expr!r}")
    return node


def allowed(node, allow):
    if isinstance(node, str):
        return node.lower() in allow
    op, parts = node
    results = [allowed(p, allow) for p in parts]
    return any(results) if op == "OR" else all(results)


def main(argv):
    args = argv[1:]
    if len(args) != 4:
        print(__doc__, file=sys.stderr)
        return 2
    # LICENCE_GATE_TODAY (YYYY-MM-DD) is for the test of expired exceptions only.
    today = datetime.date.fromisoformat(os.environ.get("LICENCE_GATE_TODAY") or datetime.date.today().isoformat())
    trivy_path, policy_path, report_path, gate_path = args

    with open(trivy_path, encoding="utf-8") as f:
        trivy = json.load(f)
    with open(policy_path, encoding="utf-8") as f:
        policy = json.load(f)
    allow = {a.lower() for a in policy["allowed"]}
    exceptions = {(e["package"].lower(), e["version"]): e for e in policy.get("exceptions", [])}
    used = set()

    rows, failures = [], []
    for result in trivy.get("Results") or []:
        if result.get("Class") != "lang-pkgs" or result.get("Type") != "nuget":
            continue
        for pkg in result.get("Packages") or []:
            name, version = pkg["Name"], pkg.get("Version", "")
            lics = pkg.get("Licenses") or []
            exc = exceptions.get((name.lower(), version))
            source = "nuspec"
            if exc and not lics:
                used.add((name.lower(), version))
                expires = datetime.date.fromisoformat(exc["expires"])
                lics = [exc["licence"]]
                source = f"exception, expires {exc['expires']}"
                if expires < today:
                    status = f"FAIL exception expired {exc['expires']}: review again"
                    rows.append((name, version, " AND ".join(lics), source, status, result["Target"]))
                    failures.append(rows[-1])
                    continue
            if not lics:
                status, shown = "FAIL licence UNKNOWN (no SPDX expression in nuspec)", "UNKNOWN"
            else:
                shown = " AND ".join(lics)
                try:
                    # Several entries = the package declares all of them: every one must be allowed.
                    ok = all(allowed(parse(l), allow) for l in lics)
                    status = "ok" if ok else "FAIL licence not in allow list"
                except ValueError as err:
                    status = f"FAIL {err}"
            rows.append((name, version, shown, source, status, result["Target"]))
            if status != "ok":
                failures.append(rows[-1])

    unused = sorted(f"{k[0]} {k[1]}" for k in exceptions if k not in used)
    header = ["PACKAGE", "VERSION", "LICENCE", "SOURCE", "STATUS", "LOCK FILE"]
    widths = [max(len(str(r[i])) for r in rows + [header]) for i in range(len(header))]

    def fmt(r):
        return "  ".join(str(c).ljust(w) for c, w in zip(r, widths)).rstrip()

    with open(report_path, "w", encoding="utf-8") as f:
        f.write(f"NuGet licence report (MCO-63). Policy: {policy_path}. Allowed: {', '.join(policy['allowed'])}\n")
        f.write(f"{len(rows)} package entries (direct + transitive, per lock file).\n\n")
        f.write(fmt(header) + "\n")
        for r in sorted(rows, key=lambda r: (r[5], r[0].lower())):
            f.write(fmt(r) + "\n")

    with open(gate_path, "w", encoding="utf-8") as f:
        for r in failures:
            f.write(f"{r[4]}: {r[0]} {r[1]} ({r[2]}) in {r[5]}\n")
        for u in unused:
            f.write(f"WARNING exception not used (package gone or now has an SPDX licence): {u}\n")
        if not rows:
            f.write("FAIL no NuGet packages found: no lock files, or Trivy did not see them\n")
            failures.append(None)
        verdict = "FAIL" if failures else "PASS"
        f.write(f"RESULT={verdict} packages={len(rows)} failed={len(failures)} unused_exceptions={len(unused)}\n")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
