# Static analysis for the C code (MCO-52)

`src/native` (the sensor HAL loaded by P/Invoke) gets a static analysis gate, next to the existing
runtime gates (ASan/UBSan, Valgrind). A planted-bug set measures what each tool really catches, so
the choice of tools rests on data.

**Status:** on in the build stage of all four pipelines, inside builder r4 (pinned by digest,
signed and SBOM-attested by the MCO-53 publish job). Reports go to the `native-scan` artifact.

## 1. The gate

`ci/scripts/in-container/native-static-analysis.sh`, called by `dotnet-build-test.sh` inside
the dotnet-builder image (`cppcheck` and `clang-tidy` added from r3 on) on all four pipelines.
Any finding from any tool fails the build.

| Tool (version in builder r4) | Settings |
|---|---|
| cppcheck 2.13 | `--enable=warning,style,performance,portability --inconclusive --library=posix` |
| clang-tidy 18 | `clang-analyzer-*`, `bugprone-*`, `cert-*`, warnings as errors |
| gcc 13 `-fanalyzer` | with `-Wall -Wextra -Werror` |

clang-tidy's `insecureAPI.DeprecatedOrUnsafeBufferHandling` check is off: it flags every
`memset`/`memcpy` ("use `memset_s`"), which is noise, not a finding.

Third-party code in `src/native/third_party` is not analysed here (`docs/native-dependencies.md`).

First run on `src/native`: **0 findings** from all three.

Reports go to `native-scan/` (a CI artifact once wired): `cppcheck.txt`, `clang-tidy.txt`,
`gcc-analyzer.txt`, `tool-versions.txt` and `seeded-comparison.md`.

## 2. Planted-bug comparison (2026-12-18)

12 small programs in `tests/c-seeded/`, one planted bug each, marked `/* BUG */`.
`ci/tests/c-seeded-compare.sh` builds the table. A static tool scores only when a finding points
at the BUG line, so unrelated warnings don't count. Runtime tools use the same flags as the build
gates. Once wired, the build re-runs it on every pipeline (not gating), so the table stays current.

| Planted bug | cppcheck | clang-tidy | gcc -fanalyzer | gcc -Wall -Wextra | ASan+UBSan | Valgrind |
|---|---|---|---|---|---|---|
| stack_adjacent_overflow (CWE-121/193) | yes | - | - | yes | yes | SSP |
| heap_overflow (CWE-122) | yes | yes | yes | - | yes | yes |
| use_after_free (CWE-416) | yes | yes | yes | yes | yes | yes |
| double_free (CWE-415) | - | yes | yes | yes | yes | yes |
| uninitialized_read (CWE-457) | yes | yes | yes | - | - | yes |
| unchecked_malloc (CWE-690) | - | - | yes | - | - | - |
| memory_leak (CWE-401) | yes | yes | - | - | yes | yes |
| signed_overflow (CWE-190) | yes | - | - | - | yes | - |
| format_string (CWE-134) | yes | - | yes | yes | - | - |
| intra_struct_overflow (CWE-121) | - | - | - | - | - | - |
| fd_leak (CWE-775) | yes | - | - | - | - | - |
| toctou_access_open (CWE-367) | - | - | - | - | - | - |
| **Caught (of 12)** | 8 | 5 | 6 | 4 | 6 | 5 |

SSP = gcc's stack protector (on by default on Ubuntu) aborted the program. Valgrind itself did not
see the overwrite: it does not check stack arrays.

What the table says:

* **No single tool is enough.** The three static tools together catch 10 of 12. Static plus runtime
  together also catch 10 of 12.
* **Runtime tools miss what the test doesn't execute** (unchecked malloc: malloc never failed) and
  what isn't memory corruption (format string, fd leak).
* **ASan misses uninitialized reads.** That needs Valgrind or MSan. Valgrind misses stack overflows.
  This is why the build keeps both.
* **None of these tools caught 2 of 12:** an overflow inside one struct (ASan can't see it, because there is no
  redzone between fields) and the `access()`-then-`open()` race. These need code review, or a
  pattern scanner such as flawfinder (not added).

### CodeQL on the same 12 bugs (2026-12-19)

CodeQL CLI 2.27.7 (the code-scanning engine on GitHub) was run on the same programs with the same
"finding must point at the BUG line" rule. Set `CODEQL=/path/to/codeql` to add the column locally.
The `seeded-benchmark` job in `.github/workflows/codeql.yml` runs it on every push, PR and manual
run, and writes the tables to the job summary.

| Suite | Caught (of 12) | Notes |
|---|---|---|
| `security-extended` (the suite code scanning uses here) | 0 | no alerts on any BUG line |
| `security-and-quality` | 1 | `cpp/constant-comparison` on b05: a side effect of the uninitialized value, not a detection of the read |

Why so low: CodeQL's C/C++ security queries look for **data flowing from an untrusted source**
(argv, files, network) into a dangerous sink. The planted bugs have no external input, so there is
no flow to find. As a check, a 6-line program that copies `argv[1]` into a fixed buffer with
`strcpy` and passes it to `printf` got 3 alerts: `cpp/unbounded-write`, `cpp/tainted-format-string`
and `cpp/non-constant-format`. So CodeQL works; it answers a different question.

What this means for the pipeline: CodeQL **adds to** cppcheck, clang-tidy and `gcc -fanalyzer`; it
does not replace them. The 0 alerts on `src/native/` in code scanning means "no tainted flows
found", not "no memory bugs".

### GitLab SAST on the same 12 bugs (2026-12-23)

GitLab's Semgrep-based analyzer caught 3 of 12, including the `access()`-then-`open()` race that nothing else
flagged. Why that hit is weak evidence, and how it was run: [GitLab SAST](gitlab-sast.md).

## 3. A real finding from the exercise

`src/native/sensor_hal.c` had the same `access()`-then-`open()` pattern as `b12`. No tool flagged it.
It was found by writing the planted bug. The impact was low: it only opened the device to check it
was there. It is fixed anyway: `open()` alone, since `open()` already fails when the device is
missing or not readable.

## 4. SonarQube and C

SonarQube Community Build lists C and C++ as supported
([languages overview](https://docs.sonarsource.com/sonarqube-community-build/analyzing-source-code/languages/overview)).
The SonarScanner for .NET analyzes C/C++ only for files the build indexes
([running the CFamily analysis](https://docs.sonarsource.com/sonarqube-server/analyzing-source-code/languages/c-family/running-the-analysis)).
This build runs it with `sonar.scanner.scanAll=false`, and `src/native` is built by CMake, outside
any MSBuild project. [INFERENCE] So Sonar most likely does not analyze our C code. **Not checked**:
look for `.c` files in the Sonar project's Code tab. Sonar is not in the comparison table for this
reason.

## 5. Limits

* The planted bugs are small and written to be found. Real code has more paths, so results on real
  code can differ.
* No fuzzing yet (backlog). Fuzzing finds the runtime bugs these tests never execute.
* Builder r4 is built, scanned, SBOM'd and signed by the GitLab builder child pipeline (`ci/builder.gitlab-ci.yml`)
  (MCO-53), not by hand. See the header of `infra/builder/Dockerfile`.
