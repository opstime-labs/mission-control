# MissionControl: a secure CI/CD pipeline, built and run on a homelab

A homelab DevSecOps pipeline that scans, signs, attests and verifies every release of a .NET 10 and C11 service, then deploys it by digest to a Raspberry Pi 400. GitLab CI is the reference, with ports to GitHub Actions, Azure DevOps and Jenkins.

This is a personal project with simulated sensor data, not connected to any employer, customer or real system.

[![GitLab pipeline](https://gitlab.com/opstime-labs/mission-control/badges/main/pipeline.svg?key_text=GitLab+pipeline&key_width=100)](https://gitlab.com/opstime-labs/mission-control/-/pipelines)
[![GitHub pipeline](https://github.com/opstime-labs/mission-control/actions/workflows/mission-control-ci-cd.yml/badge.svg?branch=main)](https://github.com/opstime-labs/mission-control/actions/workflows/mission-control-ci-cd.yml)
[![CodeQL](https://github.com/opstime-labs/mission-control/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/opstime-labs/mission-control/actions/workflows/codeql.yml)

* **Problem:** a green build doesn't prove that what runs on the device is what was reviewed, scanned and approved.
* **Approach:** the scan gates block the pipeline, the image is scanned and signed by digest, and signatures are checked again right before deploy.
* **Outcome:** the device runs the exact image that passed the gates, and each release leaves a signed evidence bundle.

**Prefer a PDF?** Read the [one-page overview](docs/MissionControl-Overview.pdf) or the [3-page technical brief](docs/MissionControl-Technical-Brief.pdf).

## Review it in 5 minutes

1. Read the [security controls](#security-controls) table below.
2. Open a passing release: [GitLab #127](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3231211662). Its [`verify_release` log](https://gitlab.com/opstime-labs/mission-control/-/jobs/19203300892) shows the signature checks and 7 tampered inputs being refused.
3. Open a blocked change: [gitleaks stopped a pull request](https://github.com/opstime-labs/mission-control/actions/runs/50700686373) over key-like test strings, and the [traceability gate](https://gitlab.com/opstime-labs/mission-control/-/jobs/19146101199) refused a badly keyed commit.
4. Check any claim on this page in [`docs/claims.md`](docs/claims.md).

## How a release flows

```mermaid
flowchart TB
    subgraph P1["Check, build and sign"]
        direction LR
        A["Commit<br/>with Jira key"] --> B["Audit: secrets,<br/>IaC, CVEs, lint"] --> C["Build and test<br/>.NET, C, SAST"] --> D["Push candidate,<br/>scan by digest"] --> E["Sign image and<br/>SBOM in Vault"]
    end
    subgraph P2["Verify and release"]
        direction LR
        F["Verify, then<br/>tamper tests"] --> G["Human<br/>approval"] --> H["Deploy to K3s<br/>on the Raspberry Pi"] --> I["Probe, ZAP scan,<br/>evidence bundle"]
        H -. "unhealthy" .-> J["Roll back"]
    end
    P1 --> P2
```

**GitLab CI is the reference pipeline.** GitHub Actions, Azure DevOps and Jenkins are ports that call the same [`ci/scripts/`](ci/scripts/). Details: [pipelines](docs/pipelines.md), [architecture](docs/architecture.md).

## Security controls

"Blocks" means the pipeline stops. Status covers GitLab; gaps in the ports are under [honest limits](#honest-limits).

| Control | Tool | Gate | Status | Details |
| :--- | :--- | :--- | :--- | :--- |
| Traceability | Jira lookup | Blocks a commit without an existing issue | Done | [pipelines](docs/pipelines.md) |
| Secret scanning | gitleaks | Blocks, full history; also a pre-commit hook | Done | [secrets](docs/secret-scanning-findings.md) |
| Dependency CVEs and licences | Trivy, NuGet lock files and third-party C code | Blocks on HIGH/CRITICAL or an unapproved licence | Done | [CVEs](docs/vulnerability-scanning.md), [licences](docs/licence-scanning.md), [C code](docs/native-dependencies.md) |
| Dockerfile and shell checks | Trivy config, hadolint, ShellCheck | Blocks | Done | [IaC](docs/iac-scanning.md), [lint](docs/linting.md) |
| C# SAST | SonarQube, Roslyn analyzers | Blocks on the quality gate or any compiler warning | Done | [pipelines](docs/pipelines.md) |
| C code safety | cppcheck, clang-tidy, gcc `-fanalyzer`, ASan/UBSan, Valgrind | Blocks on any finding | Done | [C analysis](docs/c-static-analysis.md) |
| Data-flow SAST | CodeQL (GitHub) | Reports only | Done | [C analysis](docs/c-static-analysis.md) |
| Pattern SAST | GitLab SAST (GitLab) | Reports only | Done | [GitLab SAST](docs/gitlab-sast.md) |
| Image scan | Trivy, on the pushed digest, amd64 and arm64 | Blocks on HIGH/CRITICAL | Done | [CVEs](docs/vulnerability-scanning.md) |
| SBOM | CycloneDX, signed onto the digest | Blocks deploy if missing | Done | [SBOM](docs/sbom.md) |
| Signing and provenance | cosign, Vault transit, OIDC login | Blocks deploy if verification fails | Done | [signing](docs/signing.md), [keys](docs/signing-and-keys.md) |
| Signature check at the target | Kyverno in K3s, behind Argo CD (GitOps) | The cluster refuses an image without a valid signature | Done | [K3s](docs/k3s-deployment.md) |
| DAST | OWASP ZAP API scan | Findings report only; fails if ZAP reaches no endpoint | Done | [pipelines](docs/pipelines.md#dast) |
| Findings triage | DefectDojo, Dependency-Track, Jira | Reports only | Done | [DefectDojo](docs/defectdojo.md), [Dependency-Track](docs/dependency-track.md) |
| Firmware-style image for the Pi | ARM cross-compile, 10-minute X.509 certificate from Vault with a trusted timestamp, chain check on the Pi | The Pi refuses a changed, unsigned, wrong-board or older image | Signed with a certificate, checked and installed on the real Pi from GitLab; wrong-board and rollback tested on emulated ARM only | [firmware](docs/firmware-signing.md) |
| Fuzzing the C library | not chosen | None | Planned | |

## Results

Measured on real runs up to 2026-12-22, the pipeline time on 2026-12-28; sources are in [`docs/claims.md`](docs/claims.md).

* **7 of 7 tampered inputs refused** before each deploy: edited tarball, manifest, SBOM and provenance, and wrong file names.
* **10 of 12 planted C bugs caught** by the three static analyzers together. CodeQL's security suite caught 0, which is why it adds to them and doesn't replace them.
* **354 commits scanned for secrets.** 17 findings, all reviewed as false positives; no real secret found.
* **0 HIGH or CRITICAL CVEs** in the shipped amd64 image, and 12 MEDIUM ones with no fix listed yet.
* **About 8 minutes** of pipeline time from commit to verified K3s deploy, not counting the wait for approval.

**Security metrics in Grafana:** latest pipeline runs, scanner coverage, open findings, time to fix (MTTR) and gate outcomes, read from DefectDojo, the evidence bundles, GitLab and GitHub. How each number is calculated: [`docs/security-metrics.md`](docs/security-metrics.md).

<a href="docs/assets/security-metrics-dashboard.png"><img src="docs/assets/security-metrics-dashboard.png" width="640" alt="Grafana dashboard with the latest run per CI tool, 76% of the expected scanner reports, no open findings above Info, a mean time to fix of 1.4 days over 74 fixes, and pass rates per release gate"></a>

Homelab data on 2026-12-23; click to enlarge. Zero open findings does not mean zero findings: 31 are accepted risks. The missing 24% is Jenkins, which has not sent reports to DefectDojo yet. Findings history starts on 2026-12-20, so the time to fix is a first measurement, not a trend.

## Quick start

Needs Docker with buildx. This runs the service only, without the pipeline or the homelab.

```bash
git clone https://github.com/opstime-labs/mission-control.git && cd mission-control
docker build --allow network.host -t mission-control .
docker run --rm -d --name mission-control -p 8080:8080 mission-control
curl localhost:8080/health
curl localhost:8080/api/sensors/health   # simulated values from the native C library
```

## Honest limits

* **Simulated sensor.** The C library checks that the I2C device opens, then returns fixed values. It doesn't read a real sensor.
* **Jenkins doesn't sign.** It has no identity Vault can trust, so it promotes after the scan alone. Azure signs, but with weaker identity checks than GitLab and GitHub.
* **Looser traceability on the ports.** Only GitLab checks every commit and looks the issue up in Jira.
* **Not air-gapped.** CI restores NuGet packages through a private Nexus, but still pulls public images and the Trivy database.
* **Homelab trust model.** One operator, self-hosted runners with Docker socket access, and a private registry with a certificate from a homelab CA. Vault keys are software keys, not HSM-backed.
* **Provenance is self-attested.** It uses the SLSA format but isn't SLSA Build Level 3. This is artifact signing, not hardware secure boot.
* **No compliance claim.** Nothing here is certified or assessed against any standard.

## Documentation

| Topic | Read |
| :--- | :--- |
| Proof for each claim | [claims](docs/claims.md) |
| How it fits together | [architecture](docs/architecture.md), [pipelines](docs/pipelines.md), [deployment and recovery](docs/deployment-and-recovery.md), [deploying to K3s](docs/k3s-deployment.md), [container health](docs/container-health.md) |
| Supply chain | [signing](docs/signing.md), [key custody](docs/signing-and-keys.md), [firmware image](docs/firmware-signing.md), [PKI lab](docs/pki-lab.md), [SBOM](docs/sbom.md), [evidence bundle](docs/evidence-bundle.md) |
| Operations | [SIL runbook](docs/sil-runbook.md), [control plane setup](docs/infra-provisioning.md), [Nexus over HTTPS](docs/nexus-tls.md), [problems solved](docs/troubleshooting-rca.md) |
| Report a vulnerability | [SECURITY.md](SECURITY.md) |
