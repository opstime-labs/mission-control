# ci/scripts

Every pipeline stage is one shared shell script here. All four orchestrators (GitLab CI, GitHub Actions,
Azure DevOps, Jenkins) call the same scripts, so a fix lands once. Run them from the repo root.

| Folder | Pipeline stage | Scripts |
| :--- | :--- | :--- |
| `traceability/` | 1. Traceability gate, and at the end the Jira report, the signed evidence bundle and the push of findings to DefectDojo | `traceability-gate.sh`, `release-report.sh`, `evidence-bundle.sh`, `defectdojo-push.sh` (+ `diag-to-sarif.py`), `sonar-export.sh`, `gitlab-findings-to-junit.py` (GitLab) |
| `scan/` | Audit stage (lint, secrets, IaC, dependencies) and the container gate | `lint-scan.sh`, `secret-scan.sh`, `iac-scan.sh`, `vuln-scan.sh`, `scan-image-digest.sh`; `licence-scan.sh` (NuGet and C library licences, called by build-and-test.sh after the restore) |
| `build/` | 2. Build, test & SAST; 4. container build; builder image | `build-and-test.sh`, `container-build-publish.sh`, `builder-image-publish.sh`, `firmware-image.sh` (GitLab) |
| `in-container/` | Runs inside the pinned builder image (called by `build/build-and-test.sh`) | `dotnet-build-test.sh`, `native-static-analysis.sh`; `firmware-cross-build.sh` (runs inside `infra/firmware/Dockerfile`) |
| `sbom/` | CycloneDX SBOMs, SBOM attestation, upload to Dependency-Track | `sbom-image.sh`, `sbom-raw.sh`, `attest-sbom.sh`, `dtrack-upload.sh` |
| `auth/` | OIDC token from the CI tool, exchanged for a short-lived Vault token | `github-oidc-token.sh`, `azure-oidc-token.sh`, `azure-oidc-claims.sh`, `vault-login.sh` |
| `sign/` | 4.1 Signing with Vault transit keys | `sign-image.sh`, `vault-sign-blob.sh`, `sign-firmware.sh`, `sign-firmware-x509.sh`, `vault-export-pubkey.sh` |
| `verify/` | 4.2 Verify signatures, SBOMs and provenance; tamper (negative) tests | `verify-before-deploy.sh`, `verify-image.sh`, `verify-sbom.sh`, `verify-blob.sh`, `verify-release.sh`, `verify-release-provenance.sh`, `verify-evidence-bundle.sh`, `verify-firmware.sh`, `verify-firmware-on-pi.sh`, `tamper-test-*.sh` |
| `release/` | 3. Raw release and 4.2 tag promotion | `publish-raw.sh`, `promote-image.sh`, `publish-firmware.sh`; `cancel-stale-approvals.sh` (GitHub, daily) |
| `deploy/` | 5. SIL cutover and 6. verify & recover | `deploy-sil.sh`, `deploy-k3s.sh`, `verify-and-recover.sh`, `install-firmware-on-pi.sh` (GitLab, by hand) |
| `lib/` | Shared helpers, sourced by the scripts above (not run directly) | `tool-images.sh`, `trivy-image-reports.sh`, `nexus-docker-login.sh`, `nexus-ca.sh`, `sil-access.sh`, `k3s-access.sh`, `gitops.sh`, `jira-comment.sh`, `*.py` |

Local tests for these scripts are in [`ci/tests/`](../tests/). Third-party tool images are pinned by
digest in [`ci/tool-images.conf`](../tool-images.conf).
