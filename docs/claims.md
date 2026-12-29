# Claims ledger

Every claim in the [README](../README.md) with the evidence behind it. A claim without evidence gets removed from the README.

Reference runs, both of `main` on 2026-12-22:

* **GitLab #127:** [pipeline 3231211662](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3231211662), commit `a97fdbc`. Job logs are public.
* **GitHub #214:** [run 50962827814](https://github.com/opstime-labs/mission-control/actions/runs/50962827814), commit `3ca5879`. Reading the logs needs a GitHub login.

## Controls

| Claim | Evidence |
| :--- | :--- |
| A commit without an existing Jira issue is blocked (GitLab) | [`traceability-gate.sh`](../ci/scripts/traceability/traceability-gate.sh); blocked run: [`audit_gate` in GitLab #94](https://gitlab.com/opstime-labs/mission-control/-/jobs/19146101199) |
| Secrets are blocked over the full history and before commit | [`secret-scan.sh`](../ci/scripts/scan/secret-scan.sh), [`pre-commit`](../.githooks/pre-commit); blocked run: [GitHub #193](https://github.com/opstime-labs/mission-control/actions/runs/50700686373) (key-like strings in a test script, not real keys) |
| Lint findings block | [`lint-scan.sh`](../ci/scripts/scan/lint-scan.sh); blocked run: [GitHub #166](https://github.com/opstime-labs/mission-control/actions/runs/50579185237) |
| HIGH/CRITICAL CVEs block, in dependencies and image | [`vuln-scan.sh`](../ci/scripts/scan/vuln-scan.sh), [`scan-image-digest.sh`](../ci/scripts/scan/scan-image-digest.sh); a planted vulnerable package fails in [`vuln-scan-test.sh`](../ci/tests/vuln-scan-test.sh) |
| Unapproved licences block | [`licence-policy.json`](../ci/licence-policy.json), [`licence-scan-test.sh`](../ci/tests/licence-scan-test.sh); GitHub #214 `build-and-test`: 79 packages, 0 failed |
| Third-party C code is in the SBOM and passes CVE and licence gates | [`native-dependencies.md`](native-dependencies.md); [`vuln-scan-test.sh`](../ci/tests/vuln-scan-test.sh) (older, changed and unlisted code fail), [`native-build-guards-test.sh`](../ci/tests/native-build-guards-test.sh) (CMake refuses them too), [`sbom-attest-test.sh`](../ci/tests/sbom-attest-test.sh). [GitHub #278](https://github.com/opstime-labs/mission-control/actions/runs/51521258025): both image SBOMs list cJSON and are signed onto the digest |
| Dependency drift blocks the restore | Locked restore in [`Directory.Build.props`](../Directory.Build.props); a real `NU1004` failure is in [problems solved](troubleshooting-rca.md) |
| The SonarQube quality gate and compiler warnings block | `sonar.qualitygate.wait=true` in [`dotnet-build-test.sh`](../ci/scripts/in-container/dotnet-build-test.sh); GitHub #214 `build-and-test`: quality gate passed |
| C code is checked by three static analyzers, ASan/UBSan and Valgrind | [`native-static-analysis.sh`](../ci/scripts/in-container/native-static-analysis.sh); GitHub #214 `build-and-test` |
| The pushed digest is scanned on amd64 and arm64 before signing | GitLab #127 `build_and_push_image` |
| The signing key never leaves Vault; CI logs in with OIDC | [`signing-and-keys.md`](signing-and-keys.md), [`infra/vault/policies/`](../infra/vault/policies/); GitLab #127 `sign_image` |
| Image, SBOM and provenance are verified right before deploy | [`verify_release` in GitLab #127](https://gitlab.com/opstime-labs/mission-control/-/jobs/19203300892) |
| The deploy uses the verified digest | [`blue_green` role](../ansible/roles/blue_green/tasks/main.yml); GitHub #214 `deploy-to-sil`. The SSH fallback still deploys by tag |
| Release tags exist only after scan and signing | [`promote-image.sh`](../ci/scripts/release/promote-image.sh); GitHub #214 `container-security-and-publish`: "Promoted" follows "VERIFIED" |
| Each release leaves a signed evidence bundle | [`evidence-bundle.md`](evidence-bundle.md); GitHub #214 `Release Evidence`: 54 files match, signature verified |
| GitLab SAST runs in the GitLab pipeline and reports to DefectDojo | [`gitlab-sast.md`](gitlab-sast.md); [GitLab #149](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3240882412): [`semgrep-sast`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19271937269) and [`push_findings`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19271937286) |
| GitLab SAST and secret detection results show in the pipeline's Tests tab (a view, not a gate) | [`gitlab-sast.md`](gitlab-sast.md#findings-in-the-tests-tab); [GitLab #177](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3247044336): [`gitlab_findings`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19310358155) |
| The firmware image is signed with a 10-minute X.509 certificate from Vault, and the Raspberry Pi checks the chain and a trusted timestamp, accepts it and refuses a changed copy. Not hardware secure boot | [`firmware-signing.md`](firmware-signing.md); [GitLab #187](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3257522408): [`firmware_sign`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19370770822) (7 changed copies refused, one with a self-made certificate) and [`firmware_verify_on_pi`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19370770827), then [again](https://gitlab.com/opstime-labs/mission-control/-/jobs/19371212438) after the certificate had expired |
| GitLab installs the signed firmware on the Raspberry Pi when a person presses the button, and the Pi checks it again first | [`firmware-signing.md`](firmware-signing.md), section 9; [GitLab #189](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3258299424): [`firmware_verify_on_pi`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19375461907) started by itself, then [`firmware_install_on_pi`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19375461908) changed the active release from `155-a3edfcf` to `189-b107d16` after the self-test on the Pi |
| The firmware image has an SBOM that its signature covers, and nothing is published if it is missing, changed or leaves out cJSON | [`firmware-signing.md`](firmware-signing.md); [GitLab #176](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3246935618): [`firmware_sign`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19309748128) checked the SBOM, refused a changed copy and uploaded both files. The missing SBOM and the one without cJSON are refused in [`firmware-image-test.sh`](../ci/tests/firmware-image-test.sh) and local runs only |
| The verified digest can be deployed to a K3s node (Raspberry Pi 400, arm64) with a rolling update. These runs used the version before Argo CD, where CI changed the cluster itself | [`k3s-deployment.md`](k3s-deployment.md); [GitLab #169](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3244988659): [`deploy_k3s`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19298635076) replaced the release that was running, and [`verify_and_recover`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19298635077) passed the health probe and the ZAP scan. The same from [GitHub #312](https://github.com/opstime-labs/mission-control/actions/runs/51669982468) (`deploy-to-sil`, `verify-and-recover`) and from Azure DevOps on 2026-12-24 (seen by the maintainer, no public link) |
| Argo CD deploys the verified digest from Git to the Raspberry Pi 400, from all three CI tools that sign | [`k3s-deployment.md`](k3s-deployment.md); [GitLab #179](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3253050193): [`deploy_k3s`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19342636152) and [`verify_and_recover`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19342636153); [GitHub #325](https://github.com/opstime-labs/mission-control/actions/runs/52159801995): `deploy-to-sil`, `verify-and-recover`; Azure DevOps build 112 on 2026-12-27 (seen by the maintainer, no public link). The [deploy branch](https://github.com/opstime-labs/mission-control/commits/gitops/homelab) has one commit for each |
| Scan reports reach DefectDojo | GitHub #214 `Release Evidence`: 13 reports pushed |

## Numbers

| Number | Source |
| :--- | :--- |
| 7 of 7 tampered inputs refused | `TAMPER TEST PASSED` lines in [`verify_release`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19203300892) |
| 10 of 12 planted C bugs, CodeQL 0 of 12 | [`c-static-analysis.md`](c-static-analysis.md), section 2 |
| 354 commits scanned | GitHub #214 `secret-scan`. It includes branch history, so it is higher than the commit count on `main` |
| 17 findings, all false positives | [`secret-scanning-findings.md`](secret-scanning-findings.md) |
| 0 HIGH/CRITICAL and 12 MEDIUM CVEs | `image-scan/digest-linux-amd64.json`, artifact of GitLab #127 `build_and_push_image` (12 CVE ids, 25 rows, because one CVE can affect several packages) |
| About 8 minutes | [GitLab #189](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3258299424) deployed to K3s through Git and reports a duration of 488 seconds, which leaves out the wait for approval. The seven GitLab runs with this deploy took 451 to 538 seconds |

## Not proven by a public run

These exist in the repository, but there is no linked run to show for them yet. Say so if asked.

| Claim | What exists |
| :--- | :--- |
| Automatic rollback and 503 fail-safe | [`verify-and-recover.sh`](../ci/scripts/deploy/verify-and-recover.sh), [`rollback.yml`](../ansible/rollback.yml), [`fail_safe.yml`](../ansible/fail_safe.yml). To do: record a failed deploy recovering |
| Kyverno accepts the signed image and refuses an unsigned one on the homelab cluster | [`setup-gitops.sh check`](../infra/k3s/setup-gitops.sh) passed on 2026-12-27 (seen by the maintainer, no public link). It asks the cluster to admit both images as a dry run. The check runs in the cluster, not on the Pi itself |
| Nexus takes HTTPS only, with a certificate from the homelab CA | [`nexus-tls.md`](nexus-tls.md); [`check.sh`](../infra/nexus/check.sh) passed on the homelab on 2026-12-27 (seen by the maintainer, no public link); [GitHub #335](https://github.com/opstime-labs/mission-control/actions/runs/52222542972) published and deployed over HTTPS; [`nexus-tls-test.sh`](../ci/tests/nexus-tls-test.sh) passes with a throwaway Nexus |
| On K3s, a failed release rolls back through Git, and the CI account can change nothing in the cluster | [`k3s-deployment.md`](k3s-deployment.md); [`k3s-deploy-test.sh`](../ci/tests/k3s-deploy-test.sh) passes on a throwaway cluster (amd64). Not tried on the homelab |
| Grafana shows restarts, status and use against the limit for the pods in K3s | [`container-health.md`](container-health.md), with a homelab screenshot of 2026-12-24; [`container-health-test.sh`](../ci/tests/container-health-test.sh) passes on a throwaway node (amd64) |
| Watchdog recovery without CI | [`sil-watchdog.sh`](../ansible/roles/sil_node_baseline/files/sil-watchdog.sh) |
| Azure signs and verifies | Checked by the maintainer; no link recorded |
| Jenkins runs the shared scripts | [`Jenkinsfile`](../Jenkinsfile); no green run recorded, and its DefectDojo push is unconfirmed |
| A dashboard shows the latest pipeline runs, coverage, open findings, time to fix and gate outcomes | [`security-metrics.md`](security-metrics.md), [`infra/metrics/`](../infra/metrics/). Runs on the private homelab, so there is no public link. [Picture](assets/security-metrics-dashboard.png) from 2026-12-23: 41 of 54 expected scanner reports arrived (the other 13 are all of Jenkins), 74 fixes with a mean of 1.4 days and a median of 1.7, 70 of them Low. The history starts on 2026-12-20, so this is not a trend |
| The Raspberry Pi refuses a wrong-board or older firmware image | [`firmware-image-test.sh`](../ci/tests/firmware-image-test.sh): passes on emulated arm64 Debian 12 with a throwaway key; not tried on the real Pi |
| A Jira issue closes after a fix | Seen by the maintainer: [GitHub #223](https://github.com/opstime-labs/mission-control/actions/runs/51099719529) closed 68 ShellCheck findings in DefectDojo, then SEC-5 and SEC-6 moved to Done. There is no public link to the Jira issues |
