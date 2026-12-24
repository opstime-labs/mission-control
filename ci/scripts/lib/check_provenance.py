"""Check the raw release's provenance AFTER its signature verified (verify-release-provenance.sh).

Passes only if: it is an in-toto Statement v1 with a SLSA v1 predicate; its one subject names
the expected release file and carries the SHA-256 of THIS tarball; it lists the SBOM byproduct
and that SHA-256 matches THIS SBOM file; the SBOM is CycloneDX and lists the first-party
sensor_hal component and the third-party C code in it (MCO-81); and the builder image is recorded by digest.

usage: check_provenance.py <provenance.json> <tarball> <sbom.cdx.json> <expected_name>
"""
import hashlib
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # python3 -I leaves it out
import native_deps  # noqa: E402

MANIFEST = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "../../../src/native/third_party/dependencies.cdx.json")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fail(msg):
    sys.exit(f"PROVENANCE VERIFY FAILED: {msg}")


def main(prov_path, tarball, sbom, expected):
    with open(prov_path, encoding="utf-8") as f:
        st = json.load(f)
    if st.get("_type") != "https://in-toto.io/Statement/v1":
        fail("not an in-toto Statement v1")
    if st.get("predicateType") != "https://slsa.dev/provenance/v1":
        fail("predicate is not SLSA provenance v1")
    subj = st.get("subject") or []
    if len(subj) != 1:
        fail(f"expected exactly one subject, found {len(subj)}")
    if subj[0].get("name") != expected:
        fail(f"subject is '{subj[0].get('name')}', expected '{expected}'")
    if subj[0].get("digest", {}).get("sha256") != sha256(tarball):
        fail("tarball SHA-256 does not match the signed provenance subject")
    pred = st.get("predicate", {})
    byp = [b for b in pred.get("runDetails", {}).get("byproducts", [])
           if b.get("mediaType") == "application/vnd.cyclonedx+json"]
    if len(byp) != 1:
        fail("no single CycloneDX SBOM byproduct in the provenance")
    if byp[0].get("digest", {}).get("sha256") != sha256(sbom):
        fail("SBOM SHA-256 does not match the signed provenance byproduct")
    with open(sbom, encoding="utf-8") as f:
        bom = json.load(f)
    if bom.get("bomFormat") != "CycloneDX":
        fail("SBOM is not CycloneDX")
    if not any(c.get("name") == "sensor_hal" for c in bom.get("components", [])):
        fail("SBOM does not list the first-party sensor_hal component")
    absent = native_deps.missing_from(bom, MANIFEST)
    if absent:
        fail(f"SBOM does not list third-party C code in libsensor_hal.so: {', '.join(absent)}")
    deps = pred.get("buildDefinition", {}).get("resolvedDependencies", [])
    builder = [d for d in deps if d.get("name") == "builder-image" and d.get("digest", {}).get("sha256")]
    commit = [d for d in deps if d.get("digest", {}).get("gitCommit")]
    if not builder or not commit:
        fail("provenance must record the git commit and the builder image digest")
    print(f"PROVENANCE VERIFIED: {expected} built from commit {commit[0]['digest']['gitCommit'][:12]} "
          f"in builder sha256:{builder[0]['digest']['sha256'][:12]}... by "
          f"{pred.get('runDetails', {}).get('metadata', {}).get('invocationId', '?')}; "
          f"SBOM {os.path.basename(sbom)} ({len(bom.get('components', []))} components) bound by SHA-256")


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    main(*sys.argv[1:])
