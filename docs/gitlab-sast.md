# GitLab SAST (MCO-77)

GitLab's own SAST analyzer runs in the `audit` stage as `semgrep-sast`. It reports only: the blocking SAST gates are SonarQube and the [C analyzers](c-static-analysis.md).

**Status:** live. First run: [pipeline #149](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3240882412), 2026-12-23. The [job](https://gitlab.com/opstime-labs/mission-control/-/jobs/19271937269) scanned 47 files and found 3 things, and [`push_findings`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19271937286) sent them to DefectDojo.

## What runs

| Question | Answer |
| :--- | :--- |
| Source | GitLab's managed template `Jobs/SAST.gitlab-ci.yml` |
| Engine | Semgrep with GitLab's rules. It matches patterns inside one file |
| Code | C#, C and Python, plus YAML. Not `tests/`, which holds the planted C bugs, or `src/native/third_party/`. No shell rules (ShellCheck covers those) |
| Runner | The docker-executor scanner runner (tag `docker`): not privileged, no Docker socket, GitLab analyzer images only |
| Result | `gl-sast-report.json`, copied to `gitlab-sast/`, then to the evidence bundle and to DefectDojo |
| Turn off | Pipeline input `ENABLE_GITLAB_SAST=false` |

GitLab shows SAST results in merge requests and a vulnerability report only on the Ultimate tier. This project is on Free, where the job gives a JSON file, so DefectDojo is the place to read and triage it. The findings also show in the pipeline's Tests tab ([below](#findings-in-the-tests-tab)). Data-flow analysis across files (GitLab Advanced SAST) is Ultimate too. Here CodeQL does that, on GitHub.

## Findings in the Tests tab

The pipeline's Security tab needs Ultimate. The `gitlab_findings` job (MCO-91) turns the SAST and [Secret Detection](secret-scanning-findings.md) reports into JUnit with [`gitlab-findings-to-junit.py`](../ci/scripts/traceability/gitlab-findings-to-junit.py), and GitLab shows them under **Tests**, next to the unit tests.

| Scan result | In the Tests tab |
| :--- | :--- |
| A SAST finding | A failed test with severity, file and line |
| A possible secret | A failed test with the rule only. The tab is public, so the value and its place stay in the job's JSON report, which only developers can open |
| No findings | One passed test, "No findings" |
| No complete report | A test error, and the job shows a warning |

* It is a view, not a gate: findings do not fail the job or the pipeline.
* It does not know about triage in DefectDojo: a finding marked false positive there still shows as failed here. A finding [accepted in the code](#findings-accepted-in-the-code) does not show.
* Failed tests in this job are findings. The unit tests are in the `build_and_test` row.

**Status:** live. First run: [pipeline #177](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3247044336), 2026-12-25. The [job](https://gitlab.com/opstime-labs/mission-control/-/jobs/19310358155) passed and the tab showed 5 SAST findings as failed tests and "No findings" for secrets, next to the 12 unit tests. Tested only locally, with made-up reports: a found secret and a missing report (`ci/tests/gitlab-findings-junit-test.sh`).

## First results (2026-12-23)

These details come from a sandbox run before the merge, with the analyzer built from GitLab's source (v6.48.0, Semgrep 1.189.0, rules v2.10.3). The pipeline run had the same rule checksum, file count and number of findings. All three look like false positives; a person still has to confirm that in DefectDojo.

| Severity | Where | Rule | Why it is not a bug here |
| :--- | :--- | :--- | :--- |
| High | `infra/metrics/collector/collect.py:251` | SQL built from a string (CWE-89) | The table name came from a fixed list of three names in the code. Since MCO-96 the three statements are written out, so the rule has nothing to flag |
| Medium | `ci/scripts/traceability/diag-to-sarif.py:50` | XML parser (CWE-611) | It reads the report our own cppcheck run just wrote |
| Medium | `src/native/sensor_hal.c:19` | `open()` can be a race (CWE-362) | The race needs a check before the `open()`; that check was removed in MCO-52. The rule flags every `open()` |

A finding marked false positive in DefectDojo stays that way on the next push (tested).

That triage is lost when the code moves: DefectDojo 3.6.100 matches these findings by title, CWE, file, description and line number, so the same finding on another line is a new one. That is why the false positives are now accepted in the code.

## Findings accepted in the code

A `nosemgrep: <rule id>` comment on the line, or alone on the line above, takes one rule off that line. The reason stands next to it and goes through review like any other change.

| Severity | Where | Rule | Why it is not a bug here |
| :--- | :--- | :--- | :--- |
| High | `sensor_frame_to_json()` in `src/native/sensor_hal.c` | `strlen()` on text that may not be terminated (CWE-126) | It runs only after cJSON reported success, and the text is then terminated inside the buffer. Buffer sizes 1 to 300 under AddressSanitizer: no over-read |
| High | `check_json()` in `src/native/test_sensor_hal.c` | The same | It measures string literals in the test. Not shipped |
| Medium | `read_sensor_frame()` in `src/native/sensor_hal.c` | `open()` can be a race (CWE-362) | See the table above |
| Medium | `from_cppcheck_xml()` in `ci/scripts/traceability/diag-to-sarif.py` | XML parser (CWE-611) | See the table above |

* Always name the rule. A bare `nosemgrep` would hide every rule on that line.
* An accepted finding is not in `gl-sast-report.json`, so it is not in the evidence bundle or in the Tests tab either, and the next push closes it in DefectDojo. The record is this table and the Git history.
* The other analyzers still check these lines.

**Status:** tested in a sandbox with the analyzer built from GitLab's source (v6.48.0, rules v2.10.3): 4 findings before, 0 after. Not yet seen in a pipeline.

## On the 12 planted C bugs

Same rule as in the [comparison](c-static-analysis.md): a finding must point at the BUG line.

* It caught 3 of 12: heap overflow, format string, and the `access()`-then-`open()` race.
* No other tool caught the race. With GitLab SAST the static tools together reach 11 of 12.
* That hit is weak evidence. The rule flags any `open()`, so it also flagged the fixed code in `sensor_hal.c`. It marks a place to review; it does not detect the race.

## The other CI tools

GitLab SAST needs GitLab. On the others:

* **GitHub:** CodeQL.
* **Azure DevOps:** Microsoft's native scanner is GitHub Advanced Security for Azure DevOps (CodeQL). It [works only with Azure Repos](https://learn.microsoft.com/en-us/azure/devops/repos/security/configure-github-advanced-security-features), and this code is on GitHub. It is also paid ([$30 per active committer a month](https://devblogs.microsoft.com/devops/github-secret-protection-and-github-code-security-for-azure-devops/) for Code Security). The free [Microsoft Security DevOps](https://github.com/microsoft/security-devops-azdevops) extension lists no C# or C source analyzer. Azure still runs the blocking SonarQube and C analyzer gates.
* **Jenkins:** no native scanner; same SonarQube and C analyzer gates.

## Limits

* The template and the analyzer image (`semgrep:6`) are GitLab's and move with GitLab, unlike the other tools here, which are pinned by digest. A new rule can add a finding without a code change.
* If the scanner runner is offline, `audit_summary` and `push_findings` wait for this job. Turn it off with the input.
