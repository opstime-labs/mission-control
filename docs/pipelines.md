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
| Audit scans | `secret-scan.sh`, `iac-scan.sh`, `vuln-scan.sh`, `lint-scan.sh` | A new secret, HIGH/CRITICAL findings, lint warnings |
| Build and test | `build-and-test.sh` | Builder image not verified, lock file drift, unapproved licence, any compiler warning, C finding, memory error, failed test, SonarQube gate |
| Raw release | `publish-raw.sh` | Signing or upload failure. Publishes tarball, checksums, SBOM and provenance |
| Container | `container-build-publish.sh`, `scan-image-digest.sh` | HIGH/CRITICAL in the local candidate or in the pushed digest, per platform |
| Sign and promote | `sign-image.sh`, `attest-sbom.sh`, `promote-image.sh` | Vault login refused, signature not valid. Release tags move only after this |
| Verify | `verify-before-deploy.sh` | Any missing or invalid signature, SBOM or provenance, or a tampered input that is accepted |
| Approval | Tool-specific | A person must approve; the Jira comment shows each gate's real result |
| Deploy | `deploy-sil.sh` | Pre-flight checks or slot health check. See [deployment and recovery](deployment-and-recovery.md) |
| Probe and recover | `verify-and-recover.sh` | An unhealthy service. The ZAP baseline reports only, unless `ZAP_POLICY=enforce` |
| Evidence | `release-report.sh`, `evidence-bundle.sh` | Bundle not built, signed or stored |
| Findings | `defectdojo-push.sh`, `dtrack-upload.sh` | Never blocks |

## What differs per tool

| | GitLab CI | GitHub Actions | Azure DevOps | Jenkins |
| :--- | :--- | :--- | :--- | :--- |
| Approval | Manual job | Environment `production-sil` | Environment check | `input` step with timeout |
| Vault login | OIDC `id_tokens` | OIDC `id-token: write` | OIDC, weaker claims | None |
| Rolled-back deploy shows as | Allowed failure (exit 2) | Warning | Succeeded with issues | Unstable |
| SBOM and signatures | Yes | Yes | Yes | Raw release SBOM only, unsigned |

## Builder image

Builds run in `infra/builder`, an image with the .NET SDK, SonarScanner and C toolchain baked in, so jobs install nothing at run time. A [GitLab child pipeline](../ci/builder.gitlab-ci.yml) builds, scans and signs it. All pipelines pin it by digest, and all but Jenkins verify its signature and SBOM before use. The rules are in the header of its [Dockerfile](../infra/builder/Dockerfile).

## Handling credentials

* Jira and Nexus calls read credentials from a private temporary file (`curl -K`), so they don't appear in the process list.
* Deploy secrets are encrypted with Ansible Vault. The SSH key and vault password are on disk only while the deploy script runs.
* The Pi's SSH host key is pinned in `ci/keys/`, and connections to an unknown host fail.
