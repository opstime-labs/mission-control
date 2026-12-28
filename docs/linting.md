# Linting (MCO-59)

Two linters run in the audit stage, before anything is built, on all four pipelines.
`dotnet format` runs in the build stage, inside the builder image.

| Check | Tool (pinned) | Where | Fails on | Reports |
|---|---|---|---|---|
| Dockerfiles | hadolint 2.17.0 | `ci/scripts/scan/lint-scan.sh`, audit stage | warning and error (`.hadolint.yaml`) | `lint-scan/hadolint-full.{txt,json}` |
| Shell scripts (`*.sh`, `.githooks/*`) | ShellCheck 0.12.0 | `ci/scripts/scan/lint-scan.sh`, audit stage | warning and error (`--severity=warning`) | `lint-scan/shellcheck-full.{txt,json}` |
| C# formatting and code style | `dotnet format` (.NET 10 SDK in the builder) | `ci/scripts/in-container/dotnet-build-test.sh`, after restore | any change it would make | job log |

`lint-scan/lint-gate.txt` holds the gate result for both linters, with a `RESULT: PASS` or
`RESULT: FAIL` line each. The full reports show every severity, including DL3008,
so the gate threshold hides nothing. Only an accept in a comment, like DL3066 below, is left out.

## Accepted rules

**DL3008** (pin versions in `apt-get install`). Ubuntu removes old package versions from its
archive, so exact pins break rebuilds within weeks. Instead the base image is a fixed release
(noble), the builder image is pinned by digest and scanned, and the release image is chiseled
(no apt). Accepted in `.hadolint.yaml`; re-decide if the build moves to a snapshot archive.
hadolint has no expiry field, so this accept does not expire on its own (unlike the Trivy accepts).

**DL3066** (non-numeric `USER`), on one line of `Dockerfile` only. `$APP_UID` is 1654, set by the .NET base image,
so the built image has a numeric user id. Accepted in a comment above the line (MCO-96), so it is left out of the full
report too. An accept in DefectDojo came back as a new finding each time the line moved.

## What the first run found (2026-12-20)

* `infra/scripts/sil-watchdog.sh` did not parse (ShellCheck SC1046/SC1072): the file was cut off
  mid-line. Nothing referenced it; the deployed watchdog is
  `ansible/roles/sil_node_baseline/files/sil-watchdog.sh`. Removed.
* 11 x SC2337: `cmd | grep -q` under `set -o pipefail`. `grep -q` exits at the first match, the
  writer can get SIGPIPE, and the pipeline then fails although the match was found. In
  `infra/vault/bootstrap.sh` that would make an idempotent check (for example "is transit enabled?")
  report "no" and try to enable it again. Fixed with `grep ... >/dev/null` (reads all input) or `<<<`.
* 3 unused variables, 1 masked return value (SC2155, also in the root `Dockerfile`), 1 comma in an
  array element that is one argument (annotated).
* `dotnet format`: one wrong indent in `tests/MissionControl.Tests/UnitTest1.cs`.

## Clearing the ShellCheck notes (2026-12-22)

60 findings below the gate (info), none a live bug. All cleared, so the full report is empty:

| Rule | Count | Verdict | Done |
|---|---|---|---|
| SC2015 `A && B \|\| C` | 49 | Safe today, only because `pass` just echoes and `fail` exits | Rewritten as `if / else` |
| SC2016 `$` in single quotes | 7 | Intended: Azure's literal `$(`, and scripts written by the tests | `disable` on that line, with the reason |
| SC2059 variable in a printf format | 3 | Safe (one octal byte) | `printf '%b'`; same output for all 256 bytes |
| SC2029 ssh expands on the client | 1 | Intended: callers pass a finished command | `disable` on that line, with the reason |

Accept a ShellCheck finding in the script, not in DefectDojo: DefectDojo identifies it by rule, file and
**line**, so a false-positive mark is lost when the code above it moves.

## Why `dotnet format analyzers` is not run

The build already fails on every analyzer warning (`TreatWarningsAsErrors`,
`AnalysisMode=AllEnabledByDefault`). `dotnet format analyzers` also disagrees with the build: it
reports CA1515 ("make type internal") on the public xUnit test class, which must stay public for
test discovery, while `dotnet build` does not. So the format check covers whitespace and code style
only, and analyzers stay with the build.

## Run locally

    ci/scripts/scan/lint-scan.sh                       # Docker, pinned images
    LINT_SCAN_RUNNER=local ci/scripts/scan/lint-scan.sh   # hadolint + shellcheck on PATH
    ci/tests/lint-scan-test.sh                    # planted failures for both gates
    dotnet format MissionControl.sln              # fix formatting (after dotnet restore)

## Pre-commit hook (MCO-68)

`.githooks/pre-commit` runs ShellCheck and hadolint on the **staged** files, after the gitleaks check,
with the same pinned images, configs (`.shellcheckrc`, `.hadolint.yaml`) and `warning` threshold as
the CI gate. It checks the staged content, so an unstaged edit neither blocks nor slips in. It skips
straight away when no `*.sh`, `.githooks/*` or Dockerfile is staged. Activate once per clone:

    git config core.hooksPath .githooks
    ci/tests/pre-commit-lint-test.sh               # planted failures in a throwaway clone

It uses a local `shellcheck` / `hadolint` if installed, else Docker (`PRE_COMMIT_RUNNER=local|docker`
to force one). With neither, the linter is skipped with a notice. The hook is a fast early warning,
not the gate: `--no-verify` skips it, and CI runs `lint-scan.sh` on every pipeline anyway.
