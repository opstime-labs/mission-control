# NuGet licence gate (MCO-63)

Every NuGet package in a `packages.lock.json` (direct and transitive, API and test project) must
have a licence on the allow list in `ci/licence-policy.json`. Anything else fails the build job.

| | |
|---|---|
| When | Stage 2, right after the locked restore and **before** the build (`ci/scripts/build/build-and-test.sh`) |
| Tool | Trivy `fs --scanners license` (same pinned `TRIVY_IMAGE` as the other scans), then `ci/scripts/lib/licence_gate.py` |
| Policy | `ci/licence-policy.json`: allowed SPDX ids + hand-checked exceptions (evidence, expiry) |
| Script | `ci/scripts/scan/licence-scan.sh` (all four CI tools, through build-and-test.sh) |

## 1. Why it runs after the restore, not in the audit stage

The lock file has no licence data. Trivy reads each licence from the package's `.nuspec` in the
restored packages folder (`NUGET_PACKAGES`). So the builder restores into `.nuget_packages/` in the
workspace (git-ignored and docker-ignored), and Trivy runs outside it with `--network none`, the repo
read-only, and no vulnerability DB.

## 2. What Trivy misses, and how the gate catches it

Trivy only understands `<license type="expression">`. A package that still uses the deprecated
`licenseUrl` comes back with **no licence and no finding**: a plain Trivy licence gate would pass it.
`licence_gate.py` lists every package and treats "no licence" as `UNKNOWN`, which fails.

First run (2026-12-20, local, nuspecs from nuget.org for the exact locked versions): 79 package
entries, 78 MIT or Apache-2.0 from their nuspec. One UNKNOWN: `xunit.abstractions 2.0.3`
(test-only), `licenseUrl` only. The URL's text was read by hand (Apache-2.0) and recorded as an
exception with an expiry.

## 3. Rules

* Expressions are evaluated: `MIT OR GPL-3.0-only` passes (we may choose MIT);
  `MIT AND LGPL-2.1-only` fails (both apply).
* An exception is for one package **and version**: an upgrade needs a new review.
* An expired exception fails the gate. An unused exception is a warning in `licence-gate.txt`.
* No lock files or no packages found: fails (closed), never passes.

## 4. Reports (CI artifact `licence-scan/`)

| File | Content |
|---|---|
| `licence-full.json` | Trivy output: every package with its licences |
| `licence-report.txt` | One line per package: licence, source (nuspec or exception), status, lock file |
| `licence-gate.txt` | FAIL lines, warnings, and `RESULT=PASS` (or `FAIL`) with package and failure counts |

## 5. Limits (say these plainly)

* Licence data is what the package author declared in the `.nuspec`. Nobody checks that the code
  inside matches it. This is a policy gate, not legal review.
* Native code (`libsensor_hal.so`) and the base image's OS packages are not covered here.
* The vulnerability side of the backlog item is covered twice already: Trivy on the lock files in the
  audit stage (`docs/vulnerability-scanning.md`) and NuGet Audit in every restore
  (`NuGetAuditMode=all`, NU1901-NU1904 as errors in `Directory.Build.props`). `dotnet list package
  --vulnerable` reads the same advisory data as NuGet Audit, so no separate job was added.

## 6. Test

`NUGET_PACKAGES_SRC=<restored packages> ci/tests/licence-scan-test.sh` on a copy of the repo:
no packages folder is refused; the repo passes with all three reports and the exception shown;
the exception expired, or removed, fails (`UNKNOWN`); planted packages: `GPL-3.0-only` fails,
`MIT OR GPL-3.0-only` passes, `MIT AND LGPL-2.1-only` fails; no lock files fails.
