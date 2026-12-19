"""Write build provenance for the raw release: an in-toto Statement v1 with a SLSA v1 predicate
(MCO-55). It says WHICH file (name + SHA-256 of the tarball), FROM WHAT (git commit, the builder
image digest build_and_test ran in) and BY WHOM (CI tool + run URL), and lists the SBOM as a
byproduct by SHA-256. publish-raw.sh signs this file with the Vault release-blob key, so one
signature covers the tarball's origin and its SBOM.

Honest scope: the pipeline writes this about itself (no separate, isolated provenance service),
so it is SLSA-format provenance, not a SLSA Build L3 claim. See docs/signing.md.

usage: make_provenance.py <tarball> <sbom.cdx.json> <out.json>
env:   CI_TOOL RUN_URL REPO_URL GIT_COMMIT GIT_REF DOTNET_BUILDER_IMAGE (repo:tag@sha256:...)
"""
import datetime
import hashlib
import json
import os
import re
import sys

BUILD_TYPE = "https://github.com/opstime-labs/mission-control/blob/main/docs/signing.md#raw-release-sbom-and-provenance-mco-55"


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def env(name):
    v = os.environ.get(name, "")
    if not v:
        sys.exit(f"make_provenance.py: {name} is not set")
    return v


def main(tarball, sbom, out):
    builder = env("DOTNET_BUILDER_IMAGE")
    m = re.fullmatch(r"(.+?)(?::[^:/@]+)?@sha256:([a-f0-9]{64})", builder)
    if not m:
        sys.exit("make_provenance.py: DOTNET_BUILDER_IMAGE must be pinned as repo[:tag]@sha256:<digest>")
    commit = env("GIT_COMMIT")
    if not re.fullmatch(r"[a-f0-9]{40}", commit):
        sys.exit("make_provenance.py: GIT_COMMIT must be a full 40-hex commit id")
    repo = env("REPO_URL")
    statement = {
        "_type": "https://in-toto.io/Statement/v1",
        "subject": [{"name": os.path.basename(tarball), "digest": {"sha256": sha256(tarball)}}],
        "predicateType": "https://slsa.dev/provenance/v1",
        "predicate": {
            "buildDefinition": {
                "buildType": BUILD_TYPE,
                "externalParameters": {"repository": repo, "ref": env("GIT_REF")},
                "internalParameters": {"ci_tool": env("CI_TOOL")},
                "resolvedDependencies": [
                    {"uri": f"git+{repo}", "digest": {"gitCommit": commit}},
                    {"uri": f"oci://{m.group(1)}", "name": "builder-image",
                     "digest": {"sha256": m.group(2)}},
                ],
            },
            "runDetails": {
                "builder": {"id": f"{env('CI_TOOL')}:{repo}"},
                "metadata": {
                    "invocationId": env("RUN_URL"),
                    "finishedOn": datetime.datetime.now(datetime.timezone.utc)
                    .strftime("%Y-%m-%dT%H:%M:%SZ"),
                },
                "byproducts": [{"name": os.path.basename(sbom), "digest": {"sha256": sha256(sbom)},
                                "mediaType": "application/vnd.cyclonedx+json"}],
            },
        },
    }
    with open(out, "w", encoding="utf-8") as f:
        json.dump(statement, f, indent=2, sort_keys=True)
        f.write("\n")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    main(*sys.argv[1:])
