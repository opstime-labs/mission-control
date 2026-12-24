# Third-party C code (MCO-81)

`libsensor_hal.so` contains one third-party library: [cJSON](https://github.com/DaveGamble/cJSON) 1.7.19 (MIT),
which writes the JSON for `/api/sensors/telemetry`. Its source is copied, unchanged, into
`src/native/third_party/cjson`.

C has no lock file here and the library is linked in statically, so no scanner can discover it.
`src/native/third_party/dependencies.cdx.json` is the inventory: a CycloneDX file kept by hand, with name,
version, licence, purl, CPE, upstream commit and the SHA-256 of each file.

## 1. The gates

| Gate | Stage | Fails when |
|---|---|---|
| Integrity | Audit, `vuln-scan.sh` | A file differs from its SHA-256, a file is not listed, a field is missing, or the version is not the one in the header |
| CVEs | Audit, `vuln-scan.sh` | A HIGH or CRITICAL CVE is not accepted in `.trivyignore.yaml`, or there is no advisory data for the library |
| Licence | Build, `licence-scan.sh` | The licence is not in `ci/licence-policy.json`, or Trivy reads another licence in the source files |
| Reachability | Every native build, `check-symbols.cmake` | A function with an accepted CVE is in the library |
| SBOM | Deploy, `verify-sbom.sh` and `verify-release-provenance.sh` | The signed SBOM does not list the library as a dependency of `sensor_hal` |

Reports: `vuln-scan/native-*`, `licence-scan/licence-report.txt`. DefectDojo gets `native-full.json`.

## 2. How the CVE lookup works

Putting cJSON in the SBOM is not enough. Measured on 2026-12-24 with Trivy 0.77.0:

| What Trivy is given | CVEs found for cJSON 1.7.19 |
|---|---|
| `pkg:github/davegamble/cjson@v1.7.19` (the real purl) | 0: Trivy has no advisories for this type and does not say so |
| A `conan.lock` with cJSON | 0: the Conan data has two cJSON CVEs, both for 1.7.16 only |
| Debian source package `cjson` 1.7.19-1 | **6** (5 HIGH, 1 MEDIUM) |

Trivy's database does contain the Debian security tracker, which follows C libraries. So `native_deps.py`
writes a small query file that names the library as Debian revision 1 of the same upstream version. A fix
listed as `1.7.19-3` is a Debian patch, which our upstream copy does not have, so the CVE applies to us.

The gate first asks for version 0 of the library. If that finds nothing, there is no data, and the gate fails
instead of passing blind.

The release SBOM keeps the real purl and CPE. The Debian name exists only in the query and its reports.

## 3. Accepted CVEs in cJSON 1.7.19

1.7.19 is the latest release and no release fixes these. Each acceptance is for this version only, expires on
2027-03-31, and rests on a reason that the build enforces:

| CVE | Where | Why it does not apply | Enforced by |
|---|---|---|---|
| CVE-2026-16554 | `cJSON.c`, 32-bit only | We build for 64-bit | `_Static_assert` in `sensor_hal.c` |
| CVE-2026-67216 | `cJSON_Compare` | Never called, so the linker drops it | `check-symbols.cmake` |
| CVE-2026-29036, CVE-2026-67215, CVE-2026-87933 | `cJSON_Utils.c` | That file is not in the repository | Integrity gate, `check-symbols.cmake` |

CVE-2026-67217 (MEDIUM) is also in `cJSON_Utils.c`. It does not block; it is in the list for the VEX.

Dependency-Track gets the same reasons as a VEX with every release (`docs/dependency-track.md`, section 4).
DefectDojo still gets the full Trivy report, so accept the findings there once.

## 4. Upgrade or add a library

1. Copy the files from the upstream release tag into `src/native/third_party/<name>/`, with its licence file.
2. Update the entry in `dependencies.cdx.json`: version, purl, CPE, commit and the `sha256sum` of each file.
   `mission-control:advisories` is `debian-<release>:<source package>`; use Debian testing.
3. For a new library, add its source to `CMakeLists.txt`, `dotnet-build-test.sh` and `codeql.yml`, and its
   licence file to `MissionControl.Api.csproj` and `firmware-cross-build.sh`.
4. For an accepted CVE, add an entry with `vex:`, `purls`, `expired_at` and `statement` to `.trivyignore.yaml`.
5. Run `ci/tests/vuln-scan-test.sh` and `ci/tests/native-build-guards-test.sh`. Review the accepted CVEs again.

## 5. Limits

* The inventory is kept by hand. The gates check everything under `third_party/`, but C code pasted into another
  folder is not noticed.
* The SBOM entry says what the build compiled. It is not read back from the binary.
* The CVE data is as good as Debian's. A CVE that Debian fixed in revision 1 of the same upstream version would be
  missed, and a library that Debian does not package cannot be checked this way: the gate refuses it.
* Dependency-Track matches the CPE against the NVD after release. It reported 4 of the 6 CVEs (2026-12-24).
* The strict C analysis gate covers our own code only. CodeQL also reads cJSON.
* The firmware image contains cJSON too, but has no SBOM of its own.
