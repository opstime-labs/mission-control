"""Check verified cosign CycloneDX attestations (output of `cosign verify-attestation`).

cosign has already checked each signature against the pinned key. This checks the content:
every expected platform has an SBOM for this exact digest that lists the first-party
sensor_hal library with a SHA-256 and its dependency edges: the C library and every third-party C
library in src/native/third_party (MCO-81). Exit 1 otherwise.

usage: sbom_check_attestations.py <att.jsonl> <sha256:digest> <out-dir or ""> <platform>...
"""
import base64
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # python3 -I leaves it out
import native_deps  # noqa: E402

MANIFEST = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "../../../src/native/third_party/dependencies.cdx.json")

# REQUIRE_NATIVE=false (env): an image without our native library, e.g. the builder image.
REQUIRE_NATIVE = os.environ.get("REQUIRE_NATIVE", "true") != "false"


def fail(msg):
    print(f"SBOM VERIFY FAILED: {msg}", file=sys.stderr)
    sys.exit(1)


def main(att_path, digest, out_dir, platforms):
    algo, hexdigest = digest.split(":", 1)
    found = {}
    with open(att_path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            envelope = json.loads(line)
            stmt = json.loads(base64.b64decode(envelope["payload"]))
            if stmt.get("predicateType") != "https://cyclonedx.org/bom":
                continue
            if not any(s.get("digest", {}).get(algo) == hexdigest for s in stmt.get("subject", [])):
                fail(f"attestation subject is not {digest}")
            bom = stmt["predicate"]
            props = {p["name"]: p["value"] for p in bom.get("metadata", {}).get("properties", [])}
            platform = props.get("mission-control:platform")
            native = [c for c in bom.get("components", [])
                      if c.get("name") == "sensor_hal" and c.get("hashes")]
            refs = {c.get("bom-ref") for c in bom.get("components", [])}
            # sensor_hal must have its dependency edge, to a component that is in this SBOM.
            native = [c for c in native if any(
                d.get("ref") == c.get("bom-ref") and d.get("dependsOn")
                and set(d["dependsOn"]) <= refs for d in bom.get("dependencies", []))]
            if platform and (native or not REQUIRE_NATIVE):
                found[platform] = bom
    missing = [p for p in platforms if p not in found]
    if missing:
        what = "listing libsensor_hal.so " if REQUIRE_NATIVE else ""
        fail(f"no signed SBOM {what}for: {' '.join(missing)}")
    for p in platforms:
        bom = found[p]
        absent = native_deps.missing_from(bom, MANIFEST) if REQUIRE_NATIVE else []
        if absent:
            fail(f"the {p} SBOM does not list third-party C code in libsensor_hal.so: {', '.join(absent)}")
        lib = ", includes libsensor_hal.so" if REQUIRE_NATIVE else ""
        print(f"    {p}: {len(bom.get('components', []))} components, signed{lib}")
        if out_dir:
            os.makedirs(out_dir, exist_ok=True)
            with open(os.path.join(out_dir, f"sbom-{p.replace('/', '-')}.verified.cdx.json"),
                      "w", encoding="utf-8") as out:
                json.dump(bom, out, indent=2)


if __name__ == "__main__":
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:])
