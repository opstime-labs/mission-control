"""Add our first-party native library to a Trivy CycloneDX SBOM.

Trivy finds components from package metadata, so a library we build ourselves
(src/native -> libsensor_hal.so, loaded by P/Invoke) is invisible to it. This adds it as a
component with the SHA-256 of the file inside the image, records the platform, and adds a
formal dependency edge from the library to the C library component Trivy found (libc6 on the
Ubuntu image; musl on the Alpine test image), so tools such as Dependency-Track show it.

usage: sbom_add_native.py <in.json> <out.json> <path-in-image> <sha256> <commit> <platform>
       sbom_add_native.py --platform-only <in.json> <out.json> <platform>   (image without it)
       sbom_add_native.py --host-libc <in.json> <out.json> <path> <sha256> <commit> <platform>
           (raw release archive, MCO-55: no OS packages inside, so the C library comes from the
            target host; recorded as a property instead of a dependency edge)
"""
import json
import sys

LIBC_NAMES = ("libc6", "musl")


def main(src, dst, path, sha256, commit, platform, host_libc=False):
    with open(src, encoding="utf-8") as f:
        bom = json.load(f)
    if bom.get("bomFormat") != "CycloneDX":
        sys.exit(f"{src}: not a CycloneDX SBOM")

    ref = f"first-party:sensor_hal@{commit}"
    bom.setdefault("components", []).append({
        "bom-ref": ref,
        "type": "library",
        "name": "sensor_hal",
        "version": commit,
        "description": "First-party native sensor HAL (src/native), C11, loaded via P/Invoke",
        "hashes": [{"alg": "SHA-256", "content": sha256}],
        "properties": [
            {"name": "mission-control:path", "value": path},
            {"name": "mission-control:source", "value": "src/native"},
            {"name": "mission-control:origin", "value": "first-party"},
        ],
    })
    # Formal edge: sensor_hal -> the C library it links (its only dependency). Use the bom-ref
    # Trivy gave that component (a purl with this platform's arch). No C library in the SBOM
    # means the SBOM is incomplete for this binary: fail rather than leave the edge out.
    if host_libc:
        bom["components"][-1]["properties"].append(
            {"name": "mission-control:links", "value": "libc.so.6 from the target host (not in this archive)"})
    else:
        libc = [c for c in bom["components"] if c.get("name") in LIBC_NAMES and c.get("bom-ref")]
        if not libc:
            sys.exit(f"{src}: no C library component ({', '.join(LIBC_NAMES)}) for sensor_hal to link")
        bom.setdefault("dependencies", []).append({"ref": ref, "dependsOn": [libc[0]["bom-ref"]]})

    # The image depends on it, like on every other component Trivy lists.
    root = bom.get("metadata", {}).get("component", {}).get("bom-ref")
    if root:
        for dep in bom.setdefault("dependencies", []):
            if dep.get("ref") == root:
                dep.setdefault("dependsOn", []).append(ref)
                break
        else:
            bom["dependencies"].append({"ref": root, "dependsOn": [ref]})
    bom["metadata"].setdefault("properties", []).append(
        {"name": "mission-control:platform", "value": platform})

    with open(dst, "w", encoding="utf-8") as f:
        json.dump(bom, f, indent=2)
        f.write("\n")


def platform_only(src, dst, platform):
    """Record the platform only (verify-sbom.sh matches SBOMs to platforms by it)."""
    with open(src, encoding="utf-8") as f:
        bom = json.load(f)
    if bom.get("bomFormat") != "CycloneDX":
        sys.exit(f"{src}: not a CycloneDX SBOM")
    bom["metadata"].setdefault("properties", []).append(
        {"name": "mission-control:platform", "value": platform})
    with open(dst, "w", encoding="utf-8") as f:
        json.dump(bom, f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--platform-only":
        platform_only(*sys.argv[2:])
    elif len(sys.argv) == 8 and sys.argv[1] == "--host-libc":
        main(*sys.argv[2:], host_libc=True)
    elif len(sys.argv) == 7:
        main(*sys.argv[1:])
    else:
        sys.exit(__doc__)
