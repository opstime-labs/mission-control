"""Write the VEX for one release SBOM (MCO-85): why accepted CVEs in third-party C code do not affect us.

There is one source, .trivyignore.yaml. The Trivy gate reads it to accept a CVE, and this turns the same
entries into a CycloneDX VEX for Dependency-Track, so the two cannot disagree. Trivy ignores the extra key:

    vex: <justification>     required for every entry about a library in src/native/third_party

Entries about anything else (base image, NuGet) get no VEX statement: "accepted" there can mean "affected,
and we live with it", which is not "not affected". An expired entry is left out, like in Trivy.

    make_vex.py check <ignorefile> <manifest>                    every entry about a C library can become a statement
    make_vex.py write <ignorefile> <manifest> <sbom> <out.json>  prints the number of statements; 0 = no file written

Exit 0 = ok, 1 = bad entry, 2 = bad usage.
"""
import datetime
import json
import os
import re
import sys
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # python3 -I leaves it out
import native_deps  # noqa: E402

# CycloneDX "justification" values that say the vulnerable code cannot do harm in this build.
JUSTIFICATIONS = ("code_not_present", "code_not_reachable", "requires_configuration", "requires_dependency",
                  "requires_environment", "protected_by_compiler", "protected_at_runtime",
                  "protected_at_perimeter", "protected_by_mitigating_control")


def entries(ignorefile):
    """The "vulnerabilities" list. CI hosts have no YAML module, so this reads only the plain form the file
    uses (one "key: value" per line) and stops on anything else, instead of guessing."""
    found, section = [], None
    with open(ignorefile, encoding="utf-8") as f:
        for number, line in enumerate(f, 1):
            line = line.rstrip()
            if not line or line.lstrip().startswith("#"):
                continue
            top = re.fullmatch(r"(\w+):(?: \[\])?", line)
            if top:
                section = top.group(1)
                continue
            if section != "vulnerabilities":
                continue
            match = re.fullmatch(r"  (- |  )(\w+): (\S.*)", line)
            if not match or " #" in line or (match.group(1) == "  " and not found):
                sys.exit(f"{ignorefile}:{number}: cannot read this line, use one plain 'key: value' per line")
            dash, key, value = match.groups()
            if dash == "- ":
                found.append({})
            if key == "purls":
                try:
                    value = json.loads(value)
                except ValueError:
                    sys.exit(f'{ignorefile}:{number}: write purls as ["pkg:..."]')
            found[-1][key] = value if isinstance(value, list) else value.strip("\"'")
    return found


def statements(ignorefile, manifest):
    """{purl in the release SBOM: [(id, justification, reason)]}, without expired entries."""
    names = {native_deps.advisory_purl(c): c["purl"] for c in native_deps.load(manifest)}
    result, errors = {}, []
    for entry in entries(ignorefile):
        libraries = [names[p] for p in entry.get("purls", []) if p in names]
        if not libraries:
            continue
        cve = entry.get("id", "?")
        if entry.get("vex") not in JUSTIFICATIONS:
            errors.append(f"{cve}: 'vex' must be one of {', '.join(JUSTIFICATIONS)}")
        if not entry.get("statement"):
            errors.append(f"{cve}: no statement")
        try:
            expired = datetime.date.fromisoformat(entry.get("expired_at", "")) < datetime.date.today()
        except ValueError:
            errors.append(f"{cve}: expired_at must be a date (YYYY-MM-DD)")
            continue
        for purl in libraries if not expired else []:
            result.setdefault(purl, []).append((cve, entry.get("vex"), entry.get("statement")))
    if errors:
        sys.exit("\n".join(f"VEX FAILED: {ignorefile}: {e}" for e in errors))
    return result


def check(ignorefile, manifest):
    count = sum(len(s) for s in statements(ignorefile, manifest).values())
    print(f"    {count} accepted CVE(s) in C libraries, each with a reason for the VEX")


def write(ignorefile, manifest, sbom, out):
    known = statements(ignorefile, manifest)
    with open(sbom, encoding="utf-8") as f:
        bom = json.load(f)
    # Dependency-Track matches a statement by the component's identity, not by the reference alone: without
    # the component in the VEX it accepts the file and changes nothing.
    components = [{k: c[k] for k in ("bom-ref", "type", "name", "version", "purl", "cpe") if k in c}
                  for c in bom.get("components", []) if c.get("purl") in known]
    vulnerabilities = [{"id": cve, "source": {"name": "NVD", "url": f"https://nvd.nist.gov/vuln/detail/{cve}"},
                        "analysis": {"state": "not_affected", "justification": why, "detail": reason},
                        "affects": [{"ref": c["bom-ref"]}]}
                       for c in components for cve, why, reason in known[c["purl"]]]
    print(len(vulnerabilities))
    if vulnerabilities:
        now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with open(out, "w", encoding="utf-8") as f:
            json.dump({"bomFormat": "CycloneDX", "specVersion": "1.6", "serialNumber": f"urn:uuid:{uuid.uuid4()}",
                       "version": 1, "metadata": {"timestamp": now}, "components": components,
                       "vulnerabilities": vulnerabilities}, f, indent=2)


if __name__ == "__main__":
    command = {("check", 4): check, ("write", 6): write}.get((sys.argv[1] if len(sys.argv) > 1 else "", len(sys.argv)))
    if not command:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    command(*sys.argv[2:])
