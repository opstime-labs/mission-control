# SBOM: signed, per platform, checked before deploy (MCO-51)

Every release image gets a CycloneDX SBOM for each platform (linux/amd64, linux/arm64). The SBOM
is signed onto the image digest with the same Vault key as the image signature, and the deploy
gate refuses an image without one.

## 1. Flow (GitLab, GitHub, Azure: the pipelines that sign)

| Step | Script | What it does |
|---|---|---|
| After the digest scan | `sbom-image.sh` | Trivy reads the **pushed digest** per platform and writes `sbom/sbom-linux-<arch>.cdx.json` |
| | | Adds `libsensor_hal.so` as a first-party component, with the SHA-256 of the file in that platform's image and a dependency edge to `libc6` |
| Signing job | `attest-sbom.sh` | `cosign attest --type cyclonedx`, key `hashivault://cosign` (the private key stays in Vault) |
| Verify-before-deploy | `verify-sbom.sh` | `cosign verify-attestation` with the pinned public key, then checks every platform has an SBOM for this digest that lists the native library. Fails closed |

The SBOM files are also kept as a CI artifact (`sbom/`, 90 days). The copy that counts is the
one attested in Nexus, next to the image.

After signing, the same files go to Dependency-Track, which keeps re-checking them against new
advisories (non-blocking; see `docs/dependency-track.md`).

## 2. What is in it

* **Found by Trivy** from package metadata: Ubuntu packages in the chiseled base (libc6, openssl,
  ...), the .NET runtime, and the app's NuGet packages (`*.deps.json`).
* **Added by us:** `sensor_hal` (`/app/libsensor_hal.so`, built from `src/native`), version =
  git commit, hash = the file in the image. Trivy cannot see it because it has no package
  metadata. It links glibc, which is listed as `libc6`. A formal `dependencies` edge
  `sensor_hal -> libc6` (that platform's purl) is added, so Dependency-Track and similar tools draw it. No C library in the SBOM = the script
  fails, and the deploy gate also requires the edge.
* **Third-party C code in that library:** `cJSON`, copied from the reviewed inventory
  `src/native/third_party/dependencies.cdx.json` with licence, purl, CPE and file hashes, and the edge
  `sensor_hal -> cJSON`. The deploy gate refuses an SBOM without it. See `docs/native-dependencies.md`.

The Raspberry Pi firmware image has its own SBOM, tied to its signature: `docs/firmware-signing.md`, section 1.

## 3. Limits (say these plainly)

* **Jenkins** produces no SBOM: it has no signer yet (it promotes after the scan only), and its
  controller image is not known to have `python3`, which the scripts use for JSON.
* The SBOM lists what is in the image. It does not list build tools (SDK, cmake, gcc in the build
  stage).
* Trivy cannot see third-party C code, so those entries come from the inventory, not from the binary.
* No transparency log (Rekor): private registry, same choice as the image signature.

## 4. Tests

`ci/tests/sbom-attest-test.sh` runs the whole chain locally with a throwaway registry and key:

* Both SBOMs list the OS packages and the native library with the right hash.
* An image without the library is refused.
* Verify fails with no attestation, fails with one platform missing, passes with both, and fails
  with a different key.
* A signed SBOM that leaves out cJSON is refused.

It does not test the docker runners or the Vault key: those first run on main. The Vault
signing path itself is covered by `vault-cosign-image-test.sh`.
