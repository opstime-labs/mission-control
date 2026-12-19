"""Add our first-party native library to a Trivy CycloneDX SBOM.

Trivy finds components from package metadata, so a library we build ourselves
(src/native -> libsensor_hal.so, loaded by P/Invoke) is invisible to it. This adds it as a
component with the SHA-256 of the file inside the image, and records the platform.

usage: sbom_add_native.py <in.json> <out.json> <path-in-image> <sha256> <commit> <platform>
"""
import json
import sys


def main(src, dst, path, sha256, commit, platform):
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
            {"name": "mission-control:links", "value": "glibc (libc6, listed above)"},
        ],
    })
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


if __name__ == "__main__":
    if len(sys.argv) != 7:
        sys.exit(__doc__)
    main(*sys.argv[1:])
