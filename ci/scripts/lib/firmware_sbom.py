"""CycloneDX SBOM of the Raspberry Pi firmware image (MCO-90): write it, and check it against the image.

  firmware_sbom.py make  <payload.tar.gz> <out.cdx.json> <version> <commit> <commit time> <board>
  firmware_sbom.py check <image> <sbom.cdx.json>

No scanner can discover what is inside two cross-compiled binaries, so nothing is scanned here.
The SBOM lists our own files with their SHA-256 and the third-party source they were compiled from,
copied from the reviewed inventory src/native/third_party/dependencies.cdx.json. The signed header
holds the SBOM's SHA-256, so the image's one signature covers the SBOM too.

"check" must run AFTER that signature was verified: call it through ci/scripts/verify/verify-firmware-sbom.sh.
It passes only if the SBOM is the one named in the header, describes this payload, lists every binary
in it with the right SHA-256, and names the third-party C code.
"""

import datetime
import hashlib
import io
import json
import os
import sys
import tarfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # python3 -I leaves it out
import native_deps  # noqa: E402
import sbom_add_native  # noqa: E402

# ------------------------------------------------------------------------------
# 1. Constants & small helpers
# ------------------------------------------------------------------------------
SIG_SIZE, HEADER_SIZE = 64, 1024
X509_MAGIC, X509_BLOCK = b"MCFW-X509-V2\n", 25600   # MCO-97, layout in ci/scripts/lib/firmware-x509.sh
LIBRARY, SELFTEST = "lib/libsensor_hal.so", "bin/sensor-selftest"
PATH_PROP = "mission-control:path"


def fail(msg):
    sys.exit(f"FIRMWARE SBOM REFUSED: {msg}")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def hash_of(comp):
    return next((h["content"] for h in comp.get("hashes", []) if h.get("alg") == "SHA-256"), None)


def binaries(payload):
    """{path: sha256} of everything in the payload except folders and licence texts. Nothing is unpacked to disk."""
    found = {}
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as tar:
        for member in tar:
            if member.isdir() or member.name.startswith("licenses/"):
                continue
            if not member.isfile():
                fail(f"{member.name} in the payload is not a regular file")
            found[member.name] = sha256(tar.extractfile(member).read())
    return found


# ------------------------------------------------------------------------------
# 2. Generate the deterministic CycloneDX 1.6 SBOM (called by firmware-image.sh)
# ------------------------------------------------------------------------------
def make(payload_path, out, version, commit, epoch, board):
    with open(payload_path, "rb") as f:
        payload = f.read()

    # Refuse undocumented files so every shipped binary is explicitly described in the SBOM
    files = binaries(payload)
    if set(files) != {LIBRARY, SELFTEST}:
        fail(f"payload holds {sorted(files)}, expected {[SELFTEST, LIBRARY]}: describe new files here first")

    root = f"firmware:mission-control-fw@{version}"
    built = datetime.datetime.fromtimestamp(int(epoch), datetime.timezone.utc)   # commit time: same input, same bytes

    # Write the skeleton CycloneDX document
    with open(out, "w", encoding="utf-8") as f:
        json.dump({
            "bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
            "metadata": {
                "timestamp": built.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "component": {
                    # CycloneDX has a type "firmware", but Trivy 0.77 refuses to read an SBOM that uses it.
                    "bom-ref": root, "type": "application", "name": "mission-control-fw", "version": version,
                    "description": "Firmware-style image for the Raspberry Pi. The hash is the payload's.",
                    "hashes": [{"alg": "SHA-256", "content": sha256(payload)}],
                    "properties": [{"name": "mission-control:board", "value": board},
                                   {"name": "mission-control:git-commit", "value": commit}],
                },
            },
            "components": [], "dependencies": [],
        }, f)

    # Add sensor_hal, the third-party C code in it, and the C library that comes from the Pi
    sbom_add_native.main(out, out, LIBRARY, files[LIBRARY], commit[:12], "linux/arm64", host_libc=True)
    with open(out, encoding="utf-8") as f:
        bom = json.load(f)

    # The self-test is compiled from the same sources, not linked to the library.
    ref = f"first-party:sensor-selftest@{commit[:12]}"
    next(c for c in bom["components"] if c["name"] == "sensor_hal")["description"] = (
        "First-party native sensor HAL (src/native), C11, cross-compiled for aarch64")
    hal = next(d for d in bom["dependencies"] if d["ref"].startswith("first-party:sensor_hal@"))
    bom["components"].append({
        "bom-ref": ref, "type": "application", "name": "sensor-selftest", "version": commit[:12],
        "description": "First-party self-test, run by the Pi before it switches to a new image",
        "hashes": [{"alg": "SHA-256", "content": files[SELFTEST]}],
        "properties": [{"name": PATH_PROP, "value": SELFTEST},
                       {"name": "mission-control:source", "value": "src/native"},
                       {"name": "mission-control:origin", "value": "first-party"}],
    })
    bom["dependencies"].append({"ref": ref, "dependsOn": [hal["ref"], *hal["dependsOn"]]})
    next(d for d in bom["dependencies"] if d["ref"] == root)["dependsOn"].append(ref)

    with open(out, "w", encoding="utf-8") as f:
        json.dump(bom, f, indent=2)
        f.write("\n")
    print(f"--> [SBOM] {out}: {', '.join(c['name'] + ' ' + c['version'] for c in bom['components'])}")


# ------------------------------------------------------------------------------
# 3. Verify the SBOM matches the signed header & payload (called after sig check)
# ------------------------------------------------------------------------------
def check(image_path, sbom_path):
    with open(image_path, "rb") as f:
        image = f.read()
    with open(sbom_path, "rb") as f:
        sbom = f.read()

    # Locate the 1024-byte header and payload after either the X.509 block or legacy 64-byte sig
    start = X509_BLOCK if image.startswith(X509_MAGIC) else SIG_SIZE
    header = image[start:start + HEADER_SIZE].decode("ascii")
    payload = image[start + HEADER_SIZE:]

    # 3a. Verify the SBOM is the exact file named in the signed header
    named = [line.split("=", 1)[1] for line in header.splitlines() if line.startswith("sbom_sha256=")]
    if len(named) != 1:
        fail("the signed header names no SBOM")
    if named[0] != sha256(sbom):
        fail("SBOM hash does not match the signed header")

    # 3b. Verify SBOM format and that it describes this payload
    bom = json.loads(sbom)
    if bom.get("bomFormat") != "CycloneDX":
        fail("not a CycloneDX SBOM")
    if hash_of(bom.get("metadata", {}).get("component", {})) != sha256(payload):
        fail("SBOM describes another payload")

    # 3c. Verify every binary in the payload is listed with its exact SHA-256
    listed = {native_deps.props(c).get(PATH_PROP): hash_of(c) for c in bom.get("components", [])}
    for path, digest in binaries(payload).items():
        if listed.get(path) != digest:
            fail(f"{path} is not in the SBOM with its SHA-256")

    # 3d. Verify all approved third-party C dependencies are represented
    absent = native_deps.missing_from(bom, sbom_add_native.MANIFEST)
    if absent:
        fail(f"SBOM does not list third-party C code in the image: {', '.join(absent)}")

    print(f"FIRMWARE SBOM VERIFIED: {os.path.basename(sbom_path)} ({len(bom['components'])} components) "
          "is the one in the signed header and matches the image")


# ------------------------------------------------------------------------------
# 4. CLI entry point
# ------------------------------------------------------------------------------
if __name__ == "__main__":
    if len(sys.argv) == 8 and sys.argv[1] == "make":
        make(*sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "check":
        check(*sys.argv[2:])
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)