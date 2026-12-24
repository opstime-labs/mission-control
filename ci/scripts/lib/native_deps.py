"""Third-party C source in src/native/third_party (MCO-81): checks and scanner input.

C has no package manager here, so no scanner can discover these libraries. The hand-kept CycloneDX
file third_party/dependencies.cdx.json is the inventory; this keeps it honest and feeds it to Trivy.

    native_deps.py check <manifest>              files on disk = files in the manifest (SHA-256), nothing
                                                 unlisted, every entry complete, version = version in the header
    native_deps.py query <manifest> <out.json>   SBOM that Trivy can match advisories against (see below)
    native_deps.py probe <manifest> <out.json>   the same with version 0, to prove that advisories exist
    native_deps.py probe-result <manifest> <trivy.json>   fails for a library with no advisory data

Why "query" names Debian packages: Trivy matches by package ecosystem, and a plain C library has none.
A purl such as pkg:github/... is skipped without a word, and the Conan data has 2 of cJSON's CVEs. The
Debian security tracker, which is in Trivy's database, does follow C libraries. So the upstream version
is looked up as Debian revision 1 of that version (1.7.19 -> 1.7.19-1): a fix that Debian lists as
1.7.19-3 is a Debian patch that our upstream source does not have. The query is scanner input only. The
release SBOM keeps the real purl and CPE.

Exit 0 = ok, 1 = check failed, 2 = bad usage.
"""
import hashlib
import json
import os
import re
import sys

HASH_PROP = "mission-control:sha256:"
ADVISORY_PROP = "mission-control:advisories"   # debian-<release>:<source package>


def load(manifest):
    with open(manifest, encoding="utf-8") as f:
        bom = json.load(f)
    if bom.get("bomFormat") != "CycloneDX":
        sys.exit(f"{manifest}: not a CycloneDX SBOM")
    return bom.get("components", [])


def props(comp):
    return {p["name"]: p["value"] for p in comp.get("properties", [])}


def missing_from(bom, manifest):
    """Libraries of the manifest that this SBOM does not list as a dependency of sensor_hal."""
    refs = {c.get("bom-ref"): c for c in bom.get("components", [])}
    linked = {ref for dep in bom.get("dependencies", [])
              if refs.get(dep.get("ref"), {}).get("name") == "sensor_hal" for ref in dep.get("dependsOn", [])}
    purls = {refs[ref].get("purl") for ref in linked if ref in refs}
    return [f"{c['name']} {c['version']}" for c in load(manifest) if c["purl"] not in purls]


def licence_of(comp):
    """The declared SPDX id or expression, or None."""
    for entry in comp.get("licenses", []):
        return entry.get("expression") or entry.get("license", {}).get("id")
    return None


def advisory_source(comp):
    match = re.fullmatch(r"debian-(\d+):([a-z0-9][a-z0-9+.-]+)", props(comp).get(ADVISORY_PROP, ""))
    return match.groups() if match else None


def advisory_purl(comp, version=None):
    """The name Trivy knows the library by (see "query" above), without the distro qualifier."""
    source = advisory_source(comp) or sys.exit(f"{comp.get('name')}: no {ADVISORY_PROP}")
    return f"pkg:deb/debian/{source[1]}@{version or comp['version']}-1"


def header_version(folder):
    """x.y.z from <NAME>_VERSION_MAJOR/MINOR/PATCH in the headers, or None if they have no such defines."""
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".h"):
            continue
        with open(os.path.join(folder, name), encoding="utf-8", errors="replace") as f:
            found = dict(re.findall(r"^#define\s+\w+_VERSION_(MAJOR|MINOR|PATCH)\s+(\d+)", f.read(), re.M))
        if len(found) == 3:
            return "{MAJOR}.{MINOR}.{PATCH}".format(**found)
    return None


def check(manifest):
    root = os.path.dirname(os.path.abspath(manifest))
    errors, listed = [], {os.path.basename(manifest)}
    components = load(manifest)
    for comp in components:
        name, version = comp.get("name", "?"), comp.get("version", "")
        folder = os.path.basename(props(comp).get("mission-control:source", ""))
        path = os.path.join(root, folder)
        for field in ("version", "purl", "cpe", "bom-ref"):
            if not comp.get(field):
                errors.append(f"{name}: no {field}")
        if version not in comp.get("purl", "") or version not in comp.get("cpe", ""):
            errors.append(f"{name}: purl and cpe must carry version {version}")
        if not licence_of(comp):
            errors.append(f"{name}: no licence")
        if not advisory_source(comp):
            errors.append(f"{name}: no {ADVISORY_PROP} (debian-<release>:<source package>): the CVE gate would be blind")
        if not folder or not os.path.isdir(path):
            errors.append(f"{name}: source folder '{folder}' not found")
            continue
        hashes = {k[len(HASH_PROP):]: v for k, v in props(comp).items() if k.startswith(HASH_PROP)}
        if not any(f.upper().startswith(("LICENSE", "LICENCE", "COPYING")) for f in hashes):
            errors.append(f"{name}: no licence file listed")
        for file, want in hashes.items():
            listed.add(os.path.join(folder, file))
            try:
                with open(os.path.join(path, file), "rb") as f:
                    got = hashlib.sha256(f.read()).hexdigest()
            except OSError:
                errors.append(f"{name}: {file} is in the manifest but not on disk")
                continue
            if got != want:
                errors.append(f"{name}: {file} was changed (SHA-256 {got[:12]}..., manifest {want[:12]}...)")
        in_header = header_version(path)
        if in_header and in_header != version:
            errors.append(f"{name}: manifest says {version}, the header says {in_header}")
    for folder, _, files in os.walk(root):
        for file in files:
            rel = os.path.relpath(os.path.join(folder, file), root)
            if rel not in listed:
                errors.append(f"{rel}: third-party file that is not in the manifest")
    for err in errors:
        print(f"NATIVE DEPS FAILED: {err}", file=sys.stderr)
    if not errors:
        print(f"    {len(components)} third-party C librar{'y' if len(components) == 1 else 'ies'}, files match the "
              f"manifest: {', '.join(c['name'] + ' ' + c['version'] for c in components) or 'none'}")
    return 1 if errors else 0


def query(manifest, out, probe=False):
    components, edges = [], []
    for comp in load(manifest):
        name = advisory_purl(comp, "0" if probe else None)
        release, package = advisory_source(comp)
        distro = f"debian-{release}"
        if distro not in [e["ref"] for e in edges]:
            components.append({"bom-ref": distro, "type": "operating-system", "name": "debian", "version": release})
            edges.append({"ref": distro, "dependsOn": []})
        purl = f"{name}?distro={distro}"
        components.append({"bom-ref": purl, "type": "library", "name": package, "version": name.split("@")[1],
                           "purl": purl})
        next(e for e in edges if e["ref"] == distro)["dependsOn"].append(purl)
    if len(edges) > 1:
        sys.exit("every library must use the same Debian release (Trivy reads one OS per SBOM)")
    with open(out, "w", encoding="utf-8") as f:
        json.dump({"bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
                   "components": components, "dependencies": edges}, f, indent=2)
    return 0


def probe_result(manifest, trivy_json):
    with open(trivy_json, encoding="utf-8") as f:
        results = json.load(f).get("Results") or []
    found = {}
    for result in results:
        for vuln in result.get("Vulnerabilities") or []:
            found[vuln["PkgName"]] = found.get(vuln["PkgName"], 0) + 1
    rc = 0
    for comp in load(manifest):
        package = advisory_source(comp)[1]
        if found.get(package):
            print(f"    {comp['name']}: {found[package]} known CVEs for old versions, so a clean result means something")
        else:
            print(f"NATIVE DEPS FAILED: no advisory data for {comp['name']} (Debian source package '{package}'): "
                  "this gate cannot check it", file=sys.stderr)
            rc = 1
    return rc


if __name__ == "__main__":
    commands = {("check", 3): check, ("query", 4): query, ("probe-result", 4): probe_result,
                ("probe", 4): lambda m, o: query(m, o, probe=True)}
    command = commands.get((sys.argv[1] if len(sys.argv) > 1 else "", len(sys.argv)))
    if not command:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    sys.exit(command(*sys.argv[2:]))
