# Pipelines

GitLab CI is the reference. GitHub Actions, Azure DevOps and Jenkins are ports. Each pipeline file handles only what is specific to its tool: triggers, secrets, the approval step and publishing reports. The logic lives in [`ci/scripts/`](../ci/scripts/), so a fix lands once.

## When each one runs

All four share one mini PC, so only one runs on every change.

| Tool | Pull requests | `main` | Signs | Last green run on record |
| :--- | :--- | :--- | :--- | :--- |
| GitLab CI | Not used (`main` is pushed from GitHub by hand) | Full pipeline | Yes | [#127](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3231211662), 2026-12-22 |
| GitHub Actions | Audit gate, build, tests, SAST | Full pipeline | Yes | [#214](https://github.com/opstime-labs/mission-control/actions/runs/50962827814), 2026-12-22 |
| Azure DevOps | Off | Weekly and manual | Yes | 2026-12-15, no public link |
| Jenkins | Off | Weekly and manual | No | Not recorded |

`main` on GitHub is protected: changes need a pull request, and `audit-gate` and `build-and-test` must pass. A docs-only push to `main` doesn't trigger GitHub; for GitLab it is pushed with `-o ci.skip`.

## Stages

| Stage | Script | What stops it |
| :--- | :--- | :--- |
| Traceability | `traceability-gate.sh` (GitLab) | A commit subject without a Jira key, or a key that doesn't exist. The ports use a looser inline check: a key anywhere in the branch, title or last 5 commits |
| Audit scans | `secret-scan.sh`, `iac-scan.sh`, `vuln-scan.sh`, `lint-scan.sh` | A new secret, HIGH/CRITICAL findings, changed or unlisted third-party C code, lint warnings |
| Build and test | `build-and-test.sh` | Builder image not verified, lock file drift, unapproved licence, any compiler warning, C finding, memory error, failed test, SonarQube gate |
| Raw release | `publish-raw.sh` | Signing or upload failure. Publishes tarball, checksums, SBOM and provenance |
| Container | `container-build-publish.sh`, `scan-image-digest.sh` | HIGH/CRITICAL in the local candidate or in the pushed digest, per platform |
| Sign and promote | `sign-image.sh`, `attest-sbom.sh`, `promote-image.sh` | Vault login refused, signature not valid. Release tags move only after this |
| Verify | `verify-before-deploy.sh` | Any missing or invalid signature, SBOM or provenance, or a tampered input that is accepted |
| Approval | Tool-specific | A person must approve; the Jira comment shows each gate's real result |
| Deploy | [`deploy-k3s.sh`](k3s-deployment.md) by default, or `deploy-sil.sh` (the only one in Jenkins) | K3s: a node that is down, an image the cluster refuses, a pod that does not become ready. SIL node: pre-flight checks or slot health check. See [deployment and recovery](deployment-and-recovery.md) |
| Probe and recover | `verify-and-recover.sh` | An unhealthy service, or a ZAP scan that reaches no endpoint. ZAP findings report only, unless `ZAP_POLICY=enforce`. See [DAST](#dast) |
| Evidence | `release-report.sh`, `evidence-bundle.sh` | Bundle not built, signed or stored |
| Findings | `defectdojo-push.sh`, `dtrack-upload.sh` | Never blocks |

## Security toolchain

Which tool runs where, and whether it can stop a release.

```mermaid
flowchart TB
    subgraph S1["1. Before build: blocks"]
        direction LR
        A1["gitleaks<br/>full Git history"] ~~~ A2["Trivy<br/>Dockerfiles, NuGet and C library CVEs"] ~~~ A3["hadolint, ShellCheck<br/>Dockerfiles, scripts"]
    end
    subgraph S2["2. Build and test in a signed builder image: blocks"]
        direction LR
        B1["C#<br/>Roslyn, NuGetAudit, licences"] ~~~ B2["SonarQube<br/>quality gate"] ~~~ B3["C<br/>cppcheck, clang-tidy, gcc -fanalyzer,<br/>ASan/UBSan, Valgrind"]
    end
    subgraph S3["3. Release: blocks"]
        direction LR
        C1["Trivy<br/>pushed image, amd64 and arm64"] --> C2["cosign and Vault<br/>sign image and SBOM"] --> C3["Verify<br/>and tamper tests"] --> C4["Human<br/>approval"]
    end
    subgraph S4["4. Raspberry Pi"]
        direction LR
        D1["Deploy by digest:<br/>Argo CD, Kyverno checks<br/>the signature again"] --> D2["Health probe,<br/>rollback"] --> D3["OWASP ZAP<br/>reports only"]
    end
    subgraph S5["5. Findings: reports only"]
        direction LR
        E1["Dependency-Track<br/>new CVEs in released SBOMs"] -- "hourly" --> E2["DefectDojo<br/>deduplicate, triage"] -- "verified findings" --> E3["Jira"]
    end
    S1 --> S2 --> S3 --> S4 -- "scan reports and SBOMs" --> S5
```

One arrow stands for the reports that every stage sends to DefectDojo. Not shown: the pre-commit hook, which runs gitleaks, ShellCheck and hadolint on staged files, CodeQL, which runs on GitHub-hosted runners and reports only, and [GitLab SAST](gitlab-sast.md), which runs in the GitLab pipeline and reports only. In Jenkins, nothing is signed or verified.

## DAST

After a healthy deploy, ZAP's API scan runs against the SIL node's ingress. The API has no pages or links
to crawl, and Swagger is off in Production, so ZAP reads the endpoint list from
[`ci/zap/openapi.json`](../ci/zap/openapi.json). Before MCO-71 the baseline scan only crawled: it saw three
404 pages, tested no endpoint, and still passed.

* ZAP records which endpoints answered 2xx in `dast-reports/zap-coverage.txt`. None fails the job (exit 3)
  under either policy; some missing prints a warning.
* The scan is active: it sends attack requests, but only to the SIL node.
* `ci/tests/dast-scan-test.sh` fails when `Program.cs` and the endpoint list differ. Run it after adding a
  route; no pipeline runs it.
* Limit: all four endpoints are GETs without parameters, so ZAP's injection rules have almost nothing to
  attack. The scan mainly checks responses, headers and well-known paths.

## Tests and coverage

`build-and-test.sh` runs the xUnit API tests with coverage on all four tools. SonarQube reads the OpenCover file.
Azure DevOps also shows line and branch coverage of the C# code on the run page (MCO-78).
The results are written twice: TRX for SonarQube, Azure and the evidence bundle, and JUnit for the GitLab Tests tab and the Jenkins test report.

* Measured in a sandbox on 2026-12-23: 9 tests, 93% of lines (94 of 101) and 60% of branches (6 of 10).
* Not covered: the Kestrel hardening options (the tests use an in-memory server), the 503 path when the sensor library fails, and the fallback when `libsensor_hal.so` is missing.
* The C library is not in these numbers. ASan, UBSan and Valgrind run its test harness, which measures no coverage.
* Azure only shows the number. A minimum would belong in the SonarQube quality gate, so it applies to every tool.

## What differs per tool

| | GitLab CI | GitHub Actions | Azure DevOps | Jenkins |
| :--- | :--- | :--- | :--- | :--- |
| Approval | Manual job | Environment `production-sil` | Environment check | `input` step with timeout |
| Deploy method | `DEPLOY_STRATEGY` when you start a pipeline, default `K3S` | Repository variable `DEPLOY_STRATEGY`, default `K3S`; a run started by hand never signs or deploys | Parameter `DEPLOY_STRATEGY`, default `K3S` | Parameter, default `ANSIBLE`; no `K3S`, because nothing is signed |
| Vault login | OIDC `id_tokens` | OIDC `id-token: write` | OIDC, weaker claims | None |
| Rolled-back deploy shows as | Allowed failure (exit 2) | Warning | Succeeded with issues | Unstable |
| SBOM and signatures | Yes | Yes | Yes | Raw release SBOM only, unsigned |

## Stale approvals on GitHub

Every push to `main` that passes the gates leaves a run waiting for approval. [`cancel-stale-approvals.yml`](../.github/workflows/cancel-stale-approvals.yml) cancels the ones that have waited more than 24 hours, once a day (MCO-82). Started by hand, it only lists them unless you untick the dry run.

* It force-cancels. The **Cancel workflow** button is not enough: `release-review` runs under `always()`, so the job keeps waiting, and approving it later still deploys.
* A force-cancelled run gets no evidence bundle, Jira summary or DefectDojo push. Its earlier scan reports stay on the run page until they expire.

## Builder image

Builds run in `infra/builder`, an image with the .NET SDK, SonarScanner and C toolchain baked in, so jobs install nothing at run time. A [GitLab child pipeline](../ci/builder.gitlab-ci.yml) builds, scans and signs it. All pipelines pin it by digest, and all but Jenkins verify its signature and SBOM before use. The rules are in the header of its [Dockerfile](../infra/builder/Dockerfile).

## Handling credentials

* Jira and Nexus calls read credentials from a private temporary file (`curl -K`), so they don't appear in the process list.
* Deploy secrets are encrypted with Ansible Vault. The SSH key and vault password are on disk only while the deploy script runs.
* The K3s token is read-only. The deploy key for the branch `gitops/homelab` is on disk only while the deploy script runs.
* The SSH host keys of the Pi and of GitHub are pinned in `ci/keys/`, and connections to an unknown host fail.
