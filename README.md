<div align="center">

# 🛡️ MissionControl: Secure CI/CD Homelab & SIL Testbed
### A C#/.NET + native C delivery pipeline with security gates, built and run on a homelab
**Homelab simulation • GitLab CI reference pipeline • Raspberry Pi SIL target**

<!-- Orchestrators: GitLab CI is the reference; the others are ports -->
[![GitLab CI](https://img.shields.io/badge/GitLab_CI-Reference%20pipeline-FC6D26?style=for-the-badge&logo=gitlab&logoColor=white)](.gitlab-ci.yml)
[![Ports](https://img.shields.io/badge/Ports-Jenkins%20%7C%20GitHub%20Actions%20%7C%20Azure%20DevOps-555555?style=for-the-badge)](#51-multi-orchestrator-ports)

<br/>

<!-- Descriptive badges only: these describe what is configured, not a live status -->
[![Traceability Gate](https://img.shields.io/badge/Traceability-Jira%20%E2%86%92%20Git%20%E2%86%92%20CI%20%E2%86%92%20Nexus-0052cc?style=flat-square&logo=jira)](#11-configuration-control--audit-compliance)
[![Build & Supply Chain](https://img.shields.io/badge/.NET%2010%20%2F%208-Locked%20SHA--512%20Restore-512BD4?style=flat-square&logo=dotnet)](Directory.Build.props)
[![Static Analysis](https://img.shields.io/badge/SonarQube-Quality%20Gate%20in%20CI-4E9BCD?style=flat-square&logo=sonarqube)](.gitlab-ci.yml)
[![CVE Scanner](https://img.shields.io/badge/Trivy-Container%20Scan%20Gate-1B8E5A?style=flat-square&logo=aquasec)](.gitlab-ci.yml)
[![Runtime Target](https://img.shields.io/badge/Runtime-Ubuntu%20Chiseled%20(Non--Root)-E95420?style=flat-square&logo=canonical)](Dockerfile)
[![SIL Target](https://img.shields.io/badge/SIL%20Target-RPi%20400%20(ARM64)%20%7C%20Ansible%20Cutover-C51A4A?style=flat-square&logo=raspberrypi)](ansible/inventory.ini)
[![Ingress & Cutover](https://img.shields.io/badge/Ingress-NGINX%20Zero--Downtime%20Blue%2FGreen-009639?style=flat-square&logo=nginx)](ansible/deploy.yml)

---
</div>

A personal homelab project: an auditable CI/CD pipeline and Systems Integration Lab (SIL) testbed for a **simulated** C#/.NET sensor gateway with a native C hardware layer, deployed to a Raspberry Pi. It is not connected to any employer, customer or real defence system.

The design borrows ideas from regulated delivery (configuration control in the style of IEEE 828, traceability, human release approval). It demonstrates deterministic builds with locked dependencies, private package feeds, distroless container runtime hardening, security gates in CI, automated SIL cutovers via Ansible, and a multi-phase recovery ladder. GitLab CI is the reference pipeline; Jenkins, GitHub Actions and Azure DevOps are ports (see [section 5.1](#51-multi-orchestrator-ports) for known gaps).

### Honest limits
* **Signing is not on every tool.** GitLab, GitHub Actions and Azure DevOps sign the release manifest and image digest in Vault (Azure's identity binding is weaker, see `docs/signing-and-keys.md`). All three re-verify both from Nexus right before deploy (`verify-before-deploy.sh`) and deploy the verified digest (all three verified green 2026-12-15). Jenkins doesn't sign, so it has no gate.
* **Not air-gapped.** NuGet resolves only from the private Nexus feed, but pipelines still pull public container images and the Trivy vulnerability DB from the internet.
* **Not full parity.** The four pipelines are not identical; the GitLab pipeline is the most complete and the one to review.
* **Homelab trust model.** One operator, self-hosted runners with Docker socket access, HTTP registry on a private network.
* **Why self-hosted runners.** All four CI tools run jobs on agents inside the home network, because builds must reach Nexus, Vault, SonarQube and the SIL node. SaaS-hosted runners could only do that if those services were exposed to the internet. The CI control planes (gitlab.com, GitHub, Azure DevOps) are cloud-hosted; execution and secrets stay local.
* **No compliance claim.** Nothing here is certified or assessed against the Controlled Goods Program, IEEE 828 or any other standard.

### Repository layout

| Path | What is there |
| :--- | :--- |
| `.gitlab-ci.yml`, `.github/workflows/`, `azure-pipelines.yml`, `Jenkinsfile` | The four orchestrators (thin adapters, see [section 5.1](#51-multi-orchestrator-ports)) |
| [`ci/scripts/`](ci/scripts/) | One shared script per pipeline stage, grouped by stage: `scan/`, `build/`, `sbom/`, `sign/`, `verify/`, `release/`, `deploy/`, ... (index in its README) |
| `ci/tests/` | Local tests for those scripts (scanners, signing, SBOM, provenance) |
| `ci/keys/`, `ci/tool-images.conf` | Pinned public keys and SSH host key; third-party tool images pinned by digest |
| `src/`, `tests/` | The .NET sensor gateway, its native C layer, unit tests and the planted-bug C benchmark |
| `ansible/` | SIL target (Raspberry Pi): provisioning, blue/green deploy, rollback, fail-safe |
| `infra/` | Homelab platform: [`ansible/`](infra/ansible/) (CI runners), `builder/` (pinned build image), `control-plane/` (Nexus, SonarQube, Jenkins), `vault/`, `dependency-track/`, `defectdojo/`, `scripts/` (SIL host scripts) |
| `docs/` | Design notes and evidence: signing, SBOM, scanning, SIL runbook |

---

## 1. Executive Summary & Architecture Highlights

* **Reproducible .NET SDK Compilation:** Solution-wide deterministic compilation (`/p:Deterministic=true`), compiler warning zero-tolerance (`/p:TreatWarningsAsErrors=true`), SourceLink Git commit embedding (`/p:ContinuousIntegrationBuild=true`), and strict SHA-512 dependency locking via `packages.lock.json` with `dotnet restore --locked-mode`.
* **Private Feed Supply Chain Governance:** Self-hosted Sonatype Nexus OSS hosting authenticated private OCI Docker registries, raw release binary artifacts (`dotnet publish -c Release`) and local NuGet feeds with strict `<packageSourceMapping>` active. Eliminates external public package tampering and prevents runtime dependency leakage to public feeds like `nuget.org`.
* **Immutable Custom Build Runner Image:** Pre-baked, audited build agent image (`infrastructure/dotnet-builder`) bundling modern .NET SDKs, OpenJDK 21 LTS headless, and pinned `dotnet-sonarscanner` CLI in universal system paths (`/usr/local/bin`). Avoids runtime package manager calls (`apt-get`) during build steps (base images and the Trivy DB are still pulled from public sources).
* **Hardened Distroless Packaging:** Multi-stage Docker builds targeting **Ubuntu Chiseled** (`mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled` / `8.0-jammy-chiseled`), executing unprivileged under `$APP_UID`, completely stripped of shells (`/bin/sh`), package managers (`apt`), and root escalation vectors.
* **Automated DevSecOps Quality Gating:** Jenkins Pipeline-as-Code natively enforcing SonarQube quality gates (`sonar.qualitygate.wait=true`) for SAST/Roslyn analysis and Aquasec Trivy vulnerability scanning with hard build-breaking thresholds (`--exit-code 1` on `HIGH`/`CRITICAL` CVEs and secrets).
* **Automated Infrastructure & Deployment via Ansible:** 
  * *Day-0 Host Baselines (`provision_sil.yml`):* Automated systemd daemon configuration, runtime directory layouts, and out-of-band host provisioning.
  * *Day-2 Blue/Green Application Deployment (`deploy.yml`):* Idempotent container lifecycle management, non-root hardware device bindings, dynamic Docker IPAM gateway discovery, and atomic zero-downtime reverse-proxy cutovers.
* **Hardware-in-the-Loop (HIL) Pre-Flight Gating:** Ansible pre-flight assertions evaluating host environmental limits (thermal throttling ceilings, memory headroom, `/opt` partition thresholds) and validating physical Linux kernel character device node availability (`/dev/i2c-1`, `/dev/gpiomem`, `/dev/ttyUSB0`) prior to container staging.
* **Blue/Green Zero-Downtime Deployment Engine:** Atomic reverse-proxy route shifts on unprivileged custom ports (`8085`) utilizing dynamic NGINX upstream template generation and graceful master reloads (`nginx -s reload`), preserving the previous slot in an idle holding state for instantaneous rollback.
* **Multi-Tier Fault Recovery & Autonomous Survival Ladder:**
  1. *Pipeline-Level Automated Rollback:* Immediate fallback to the standby slot upon smoke test degradation (`HTTP 502/504/404`), marking builds as `UNSTABLE` while preserving node operations.
  2. *Double-Fault Critical Stop Protocol (`fail_safe.yml`):* Quarantines target hardware into an isolated `HTTP 503` Maintenance Mode with `Retry-After: 300` headers and automatically extracts kernel logs (`dmesg`), container stdouts, and network sockets if both execution slots fail.
  3. *Autonomous Host Supervisor (`sil-watchdog.service`):* Embedded host-level systemd daemon continuously monitoring ingress sockets out-of-band, executing local rollbacks or quarantine freezes if central CI network connectivity is lost.
* **Configuration Audit & Traceability Gate:** 
  * Strict Git commit message format enforcement requiring valid Jira issue keys (e.g., `MCO-12: <type>(<scope>): <summary>`).
  * Jenkins pipeline validation verifying that incoming branch names, commit headers, and change sets correlate to verified Jira tracking records before compilation.
* **Pull Request Workflow:** 
  * Feature work goes through pull requests with Jira-keyed branches and commits.
  * Webhook-driven Jenkins commit status integration (`Pending`, `Success`, `Failure`) on pull requests.
  * Planned: branch protection on `main` and signed commits (not enabled today).
* **Jira Integration & Bidirectional Lifecycle Automation:** 
  * Automated REST API integration updating Jira issue records (`MCO-12`) with console build URLs, commit SHAs, test summary TRX evidence, and OCI image digest coordinates.
  * Webhook and API automation linking GitHub Pull Request lifecycle changes (opened, reviewed, merged) directly into Jira release workflow states.
* **End-to-End Closed-Loop Audit Traceability:** Immutable bidirectional traceability bridging Jira requirements, Git commit SHAs, Jenkins pipeline executions, SonarQube quality gates, Nexus artifact digests, and SIL hardware cutover events, giving a verification trail for each release readiness review (RRR).

---

## 2. System Architecture
<!--
<p align="center">
  <img src="docs/assets/system-architecture.svg" alt="MissionControl System Architecture" width="900" />
</p>
-->

```mermaid
flowchart TB
    %% =========================================================================
    %% STYLING DEFINITIONS (Defence/Enterprise Theme)
    %% =========================================================================
    classDef workstation fill:#1e293b,stroke:#0284c7,stroke-width:2px,color:#f8fafc;
    classDef controller  fill:#0f172a,stroke:#3b82f6,stroke-width:2px,color:#f8fafc;
    classDef registry    fill:#1e1e38,stroke:#8b5cf6,stroke-width:2px,color:#f8fafc;
    classDef quality     fill:#14231b,stroke:#10b981,stroke-width:2px,color:#f8fafc;
    classDef silTarget   fill:#064e3b,stroke:#059669,stroke-width:2px,color:#f8fafc;
    classDef airgap      fill:#451a03,stroke:#d97706,stroke-width:2px,stroke-dasharray: 5 5,color:#fef3c7;
    classDef external    fill:#18181b,stroke:#71717a,stroke-width:2px,color:#e4e4e7;
    classDef recovery    fill:#4c0519,stroke:#e11d48,stroke-width:2px,color:#ffe4e6;

    %% =========================================================================
    %% EXTERNAL TRACEABILITY & ISSUE TRACKING
    %% =========================================================================
    subgraph EXT_GOV ["GOVERNANCE & TRACEABILITY LAYER"]
        JIRA["Atlassian Jira Cloud<br/><b>Issue: MCO-12</b><br/>• Work Tracking & Audit Trail<br/>• RRR Sign-Off Telemetry"]:::external
        GITHUB["GitHub SCM<br/><b>Repo: MissionControl</b><br/>• Branch Protection: main<br/>• PR Enforced Commit Checks"]:::external
    end

    %% =========================================================================
    %% TIER 1: DEV / ADMIN WORKSTATION
    %% =========================================================================
    subgraph NODE_DEV ["WORKSTATION: Lenovo ThinkPad (homelab-dev)"]
        WSL["WSL2 (Ubuntu 24.04)<br/>• VS Code & Git CLI<br/>• Local MSBuild & NuGet Test<br/>• Out-of-Band Ansible CLI"]:::workstation
    end

    %% =========================================================================
    %% TIER 2: CONTROL PLANE & ARTIFACT HUB (MINI PC)
    %% =========================================================================
    subgraph NODE_CI ["CONTROL PLANE: Ubuntu Mini PC (10.0.0.182 / homelab-node1)"]
        subgraph CI_SERVICES ["Docker Engine (DooD Supervisor)"]
            JENKINS["Jenkins Controller LTS (:8080)<br/>• Pipeline-as-Code Engine<br/>• Docker-out-of-Docker Agent<br/>• Ephemeral Build Executors"]:::controller
            
            subgraph NEXUS_BOX ["Sonatype Nexus OSS (:8081 / :8082)"]
                NEXUS_OCI["Private OCI Registry (:8082)<br/>• Immutable Release Images<br/>• Builder Base Images"]:::registry
                NEXUS_NUGET["Hosted NuGet Feed (:8081)<br/>• PackageSourceMapping (*) Feed<br/>• Zero Public Ingress Leaks"]:::registry
                NEXUS_RAW["Raw Artifact Feed<br/>• Release Binary Tarballs<br/>• Checksums & Signatures"]:::registry
            end

            SONAR["SonarQube Server (:9000)<br/>• Clean Architecture Rules<br/>• Roslyn Analyzer Integration<br/>• Strict Quality Gate Engine"]:::quality
            
            RUNNER["Ephemeral Build Container<br/><b>dotnet-builder:10.0-jdk21-sonar</b><br/>• .NET 10 / 8 SDKs (Deterministic)<br/>• OpenJDK 21 LTS + SonarScanner"]:::controller
        end
    end

    %% =========================================================================
    %% TIER 3: SYSTEMS INTEGRATION LAB (SIL TARGET NODE)
    %% =========================================================================
    subgraph NODE_SIL ["SIL TARGET: Raspberry Pi 400 (10.0.0.163 / sil-agent-01)"]
        subgraph SIL_INGRESS ["Host Ingress Gateway"]
            PROXY["Reverse Proxy (mc-proxy)<br/><b>NGINX 1.30 Alpine (:8085)</b><br/>• Dynamic Upstream Config<br/>• Atomic Worker Reload<br/>• 503 Quarantine Responder"]:::silTarget
        end

        subgraph APP_SLOTS ["Blue/Green Application Containers"]
            SLOT_BLUE["Slot: mc-blue (:5001)<br/>• Ubuntu Chiseled Non-Root<br/>• ASP.NET Core Mission API<br/>• Active or Holding Standby"]:::silTarget
            SLOT_GREEN["Slot: mc-green (:5002)<br/>• Ubuntu Chiseled Non-Root<br/>• ASP.NET Core Mission API<br/>• Active or Holding Standby"]:::silTarget
        end

        subgraph HARDWARE_BUS ["HIL Kernel Hardware Interface"]
            I2C["Broadcom I2C Bus<br/><b>/dev/i2c-1</b> (Sensors)"]:::silTarget
            GPIO["Memory-Mapped GPIO<br/><b>/dev/gpiomem</b>"]:::silTarget
        end

        subgraph SUPERVISOR ["Local Resilience & Supervisory Control"]
            WATCHDOG["Systemd Watchdog Daemon<br/><b>sil-watchdog.service</b><br/>• Autonomous Probe (:8085)<br/>• Independent Local Rollback<br/>• Double-Fault Circuit Breaker"]:::recovery
            ACTIVE_STATE["Active Slot Marker<br/><code>/opt/mission-control/active_slot</code>"]:::silTarget
        end
    end

    %% =========================================================================
    %% TIER 4: AIR-GAP SIMULATION NODE
    %% =========================================================================
    subgraph NODE_AIRGAP ["AIR-GAP STAGING: Raspberry Pi 3B (sil-isolated)"]
        BASTION["Isolated Staging Gateway<br/>• Local Artifact Mirror<br/>• Offline Air-Gap Transfer Simulation<br/>• Boundary Assertion Check"]:::airgap
    end

    %% =========================================================================
    %% RELATIONS & PIPELINE DATA FLOWS
    %% =========================================================================
    %% Dev to Git & Jira
    WSL -->|"1. Git Push / Commit (MCO-12)"| GITHUB
    JIRA <-->|"Jira Webhook / Status Trace"| GITHUB

    %% CI Trigger & Run
    GITHUB -->|"2. Webhook Trigger"| JENKINS
    JENKINS -->|"3. Spawn DooD Container"| RUNNER
    
    %% Build runner dependencies & scans
    RUNNER <-->|"4. Pull / Publish NuGet Feeds"| NEXUS_NUGET
    RUNNER -->|"5. SAST & Quality Gate Probe"| SONAR
    RUNNER -->|"6. Push Multi-Arch Chiseled Image"| NEXUS_OCI

    %% Promotion Gate
    JENKINS <-->|"7. Post Release Telemetry & Await RRR Sign-Off"| JIRA

    %% Deployment Orchestration
    JENKINS -->|"8. Day-2 Cutover (ansible/deploy.yml)"| NODE_SIL
    WSL -.->|"Day-0 Commissioning (provision_sil.yml)"| NODE_SIL

    %% SIL Internal Wiring
    PROXY -->|"Ingress Routing (Port 8085)"| SLOT_BLUE
    PROXY -.->|"Standby Route Cutover"| SLOT_GREEN
    
    SLOT_BLUE --- I2C
    SLOT_BLUE --- GPIO
    SLOT_GREEN --- I2C
    SLOT_GREEN --- GPIO

    WATCHDOG -.->|"Monitors Ingress Socket (:8085)"| PROXY
    WATCHDOG -->|"Enforces Active Slot"| ACTIVE_STATE

    %% Pipeline Feedback & Artifact Transfer
    NODE_SIL -->|"9. Ingress Smoke Test Passed / Rollback Signal"| JENKINS
    JENKINS -->|"10. Update Jira with Build URL, Digest & Status"| JIRA
    NEXUS_RAW -.->|"Air-Gap Artifact Synchronization"| BASTION
```
---

## 3. Hardware-in-the-Loop (HIL) Testbed Topology

| Node Identifier | Hardware & OS | Operational Role | Key Software Components |
| :--- | :--- | :--- | :--- |
| **`homelab-dev`** | Lenovo ThinkPad (WSL2 Ubuntu 24.04) | Workstation & Out-of-Band Admin | Git, VS Code, Ansible Core, SSH |
| **`homelab-node1`** | Mini PC (AMD Ryzen 7, 32GB RAM, Ubuntu) | CI Controller & Registry Store | Jenkins (DooD), Sonatype Nexus OSS, Docker Engine |
| **`sil-agent-01`** | Raspberry Pi 400 (4GB RAM, Broadcom ARM64) | SIL Edge Integration Target | Docker Engine, NGINX 1.30, Broadcom I2C bus |
| **`sil-isolated`** | Raspberry Pi 3B (1GB RAM, Debian) | Air-Gap Staging Simulation | Local boundary validation, transfer simulation |

---

## 4. Tech Stack & Tooling Architecture

| Architectural Tier | Technology / Tooling | Version / Specification | Role in this project |
| :--- | :--- | :--- | :--- |
| **Language & SDK Runtime** | **C# / .NET SDK** | `net10.0` / `net8.0` (LTS) | Mission gateway microservices, ASP.NET Core Kestrel web host, P/Invoke native interop bindings. |
| **Build Engine & Compilation** | **MSBuild & .NET CLI** | Integrated SDK 10 / 8 | Deterministic compilation (`/p:Deterministic=true`), zero-compiler-warning policy (`/p:TreatWarningsAsErrors=true`), SourceLink Git metadata. |
| **Dependency Governance** | **NuGet Package Manager** | `packages.lock.json` + `nuget.config` | Strict SHA-512 dependency hashing via `--locked-mode`; `<packageSourceMapping>` preventing public NuGet registry lookups. |
| **Container Runtime & Base** | **Docker Engine & Buildx** | MCR Ubuntu Jammy/Noble Chiseled | Distroless, hardened non-root container images (`$APP_UID`), devoid of shells, package managers, and standard attack vectors. |
| **Pipeline-as-Code (CI/CD)** | **Jenkins (DooD)** | 2.541+ LTS (Declarative `Jenkinsfile`) | 7-stage multibranch pipeline: locked build, SAST, CVE scan, OCI push, Ansible deployment, automated smoke test, and rollback triggers. |
| **Artifact & Registry Hub** | **Sonatype Nexus OSS** | 3.7x (Private Hosted/Group) | Private authenticated OCI Docker v2 registry (`:8082`), internal NuGet feed (`:8081`), and raw binary tarball storage. |
| **Static Code Analysis (SAST)** | **SonarQube Community** | 10.x Server / Scanner 9.0.1 | Quality gate enforcement (`sonar.qualitygate.wait=true`), Roslyn code analysis rules, and automated test coverage reporting. |
| **Container CVE & Secret Scan** | **Aquasec Trivy** | 0.77.0 (pinned) | Automated vulnerability gate scanning candidate images for `HIGH` and `CRITICAL` CVEs before registry ingress. |
| **Source Secret Scanning** | **gitleaks** | 8.30.1 (pinned by digest) | Pre-commit hook on staged changes plus a full-history CI gate on all four pipelines (`--redact`, reviewed baseline of 17 false positives). See [`docs/secret-scanning-findings.md`](docs/secret-scanning-findings.md). |
| **IaC Misconfiguration Scan** | **Aquasec Trivy (`config`)** | 0.77.0 (pinned) | Blocking gate on HIGH/CRITICAL Dockerfile misconfigurations on all four pipelines; accepted exceptions need a statement and expiry. Compose and Ansible are not covered. See [`docs/iac-scanning.md`](docs/iac-scanning.md). |
| **Lint (Dockerfile + shell)** | **hadolint + ShellCheck** | 2.17.0 / 0.12.0 (pinned by digest) | `ci/scripts/scan/lint-scan.sh` in the audit stage on all four pipelines: blocking on warning and above, full reports (all severities) as the `lint-scan` artifact. One hadolint rule accepted with a reason in `.hadolint.yaml` (DL3008, apt pins). See [`docs/linting.md`](docs/linting.md). |
| **Dependency Vulnerability Scan (SCA)** | **Aquasec Trivy (`fs`)** | 0.77.0 (pinned) | Blocking gate on HIGH/CRITICAL CVEs in NuGet packages (direct and transitive, from `packages.lock.json`) on all four pipelines, before the build. The pushed image is scanned again by digest. See [`docs/vulnerability-scanning.md`](docs/vulnerability-scanning.md). |
| **SBOM (signed)** | **Trivy (CycloneDX) + Sigstore Cosign** | 0.77.0 / v3.1.6 (pinned) | CycloneDX SBOM per platform of the pushed image digest, including the first-party native `libsensor_hal.so` with its hash, signed onto the digest with the Vault key (`cosign attest`) and verified before deploy (fails closed). GitLab, GitHub, Azure; not Jenkins (no signer). See [`docs/sbom.md`](docs/sbom.md). |
| **C Static Analysis** | **cppcheck 2.13, clang-tidy 18, gcc 13 `-fanalyzer`** | builder image r5 | Gate script for `src/native`, next to ASan/UBSan and Valgrind; a 12-bug planted set measures what each tool catches (static tools together: 10/12). Runs in the build stage; reports in the `native-scan` artifact. See [`docs/c-static-analysis.md`](docs/c-static-analysis.md). |
| **Code Scanning (SAST, data flow)** | **GitHub CodeQL** | `github/codeql-action@v4`, `security-extended` | C# (build-mode none) and the native C library (manual build of `src/native` only) on every push and PR to main plus weekly; alerts in the Security tab. Advanced setup so the 12 planted bugs in `tests/c-seeded/` stay out of real alerts. Not a merge gate yet. See [`.github/workflows/codeql.yml`](.github/workflows/codeql.yml). |
| **Signed CI Builder Image** | **Trivy + Cosign (Vault)** | — | `infra/builder` is built by its own GitLab child pipeline (`ci/builder.gitlab-ci.yml`, started only when `infra/builder/**` changes or by hand), scanned and SBOM'd by digest, signed and attested with the Vault key, and verified. Pipelines pin it by digest; `build-and-test.sh` verifies its signature and SBOM before use (GitHub, GitLab, Azure; Jenkins checks the digest pin only). See the header of [`infra/builder/Dockerfile`](infra/builder/Dockerfile). |
| **Native HAL & Memory Safety** | **CMake, GCC Sanitizers (ASan/UBSan), Valgrind** | C11 / CMake 3.28+ / Valgrind 3.22+ | Enforces zero-leak and memory-safe native P/Invoke (`libsensor_hal.so`) bindings for Broadcom I2C hardware integration. |
| **Deployment Orchestration** | **Ansible Core** | 2.16+ (`community.docker`, `ansible.posix`) | Idempotent SIL cutover, Hardware-in-the-Loop pre-flight assertions, dynamic Docker IPAM gateway discovery, zero-downtime execution. |
| **Secrets Management** | **Ansible Vault** | AES-256 (`vault.yml`) | Encryption-at-rest for registry tokens and private deployment keys; transient memory decryption eliminating process-table exposure (`ps aux`). |
| **Edge Ingress & Reverse Proxy**| **NGINX Reverse Proxy** | 1.30 Alpine (pinned by digest) | Atomic upstream proxy cutover on unprivileged port `8085`, graceful worker reload (`nginx -s reload`), and 503 maintenance mode quarantine. |
| **Embedded Supervisor / Watchdog**| **Systemd & Bash** | `sil-watchdog.service` | Out-of-band host supervisor daemon monitoring port 8085, executing autonomous rollback and double-fault quarantine when CI is unreachable. |
| **Hardware Bus (HIL)** | **Linux Kernel Device Tree** | Broadcom I2C (`/dev/i2c-1`), `/dev/gpiomem` | Hardware-in-the-Loop character device node validation and non-root POSIX container passthrough for sensor subsystems. |
| **Findings Aggregation** | **OWASP DefectDojo** | 3.6.100 (pinned by digest) | `ci/scripts/traceability/defectdojo-push.sh` at the end of each `main` run reimports the scan reports (gitleaks, Trivy IaC/dependencies/licences/image per platform, hadolint, ShellCheck, ZAP, the C gate's cppcheck/clang-tidy/gcc -fanalyzer; CodeQL from the GitHub workflow) into one engagement per CI tool: fixed findings close, new ones open, triage status survives. SonarQube's open issues and hotspots are read from its API and pushed too (DefectDojo 3.6 dropped its own SonarQube pull); Dependency-Track pushes its findings per release on its own schedule. Verified findings can be filed in Jira (one way: created, closed when fixed, reopened if back; `infra/defectdojo/setup-jira.sh`). Non-blocking; the evidence bundle is unchanged. Tested against a disposable 3.6.100, not yet on the homelab. See [`docs/defectdojo.md`](docs/defectdojo.md). |
| **Audit & Issue Traceability** | **Atlassian Jira REST API** | v2 REST API (Issue `MCO-12`) | Automated bidirectional telemetry logging commit SHAs, test results, build outcomes, and forensic quarantine dumps to release tickets. |
---
## 5. CI/CD Delivery Pipeline Architecture (`Jenkinsfile`)

The delivery pipeline enforces IEEE 828 configuration baselines and Controlled Goods data integrity across seven deterministic, containerized stages:

```mermaid
flowchart TD
    %% -------------------------------------------------------------------------
    %% STYLING DEFINITIONS
    %% -------------------------------------------------------------------------
    classDef gitClass fill:#24292e,stroke:#f05032,stroke-width:2px,color:#fff;
    classDef buildClass fill:#1f2937,stroke:#3b82f6,stroke-width:2px,color:#fff;
    classDef testClass fill:#1f2937,stroke:#10b981,stroke-width:2px,color:#fff;
    classDef secClass fill:#1f2937,stroke:#8b5cf6,stroke-width:2px,color:#fff;
    classDef gateClass fill:#312e81,stroke:#f59e0b,stroke-width:3px,color:#fff;
    classDef deployClass fill:#064e3b,stroke:#059669,stroke-width:2px,color:#fff;
    classDef auditClass fill:#1e293b,stroke:#0284c7,stroke-width:2px,color:#fff;
    classDef abortClass fill:#450a0a,stroke:#ef4444,stroke-width:2px,color:#fff;
    classDef rbacClass fill:#18181b,stroke:#71717a,stroke-width:1px,stroke-dasharray: 5 5,color:#cbd5e1;

    %% -------------------------------------------------------------------------
    %% PIPELINE NODES & FLOW
    %% -------------------------------------------------------------------------
    subgraph SCM ["SOURCE CONTROL & TRACEABILITY"]
        A["Git Commit / Pull Request<br/><code>git commit -m 'MCO-12: feat...'</code>"]:::gitClass
    end

    subgraph CI ["CONTINUOUS INTEGRATION (DooD RUNNER)"]
        B["Stage 1: Traceability & Locked Restore<br/>• Validate Jira Key <code>(MCO-XX)</code><br/>• <code>dotnet restore --locked-mode</code>"]:::buildClass
        C["Stage 2: Deterministic Compilation & SAST<br/>• <code>/p:TreatWarningsAsErrors=true</code><br/>• SonarQube Scanner Quality Gate"]:::buildClass
        D["Stage 3: V&V Verification & Test Matrix<br/>• <code>dotnet test --logger:trx</code><br/>• Unit & Integration Test Suite"]:::testClass
        E["Stage 4: Container Security & Packaging<br/>• Chiseled Ubuntu Non-Root Image<br/>• Trivy CVE Gate (Fail on CRITICAL/HIGH)<br/>• Publish Digest to Private Nexus OCI"]:::secClass
    end

    subgraph CD_GATE ["CONTINUOUS DELIVERY PROMOTION GATE"]
        F{"Stage 4.5: Release Readiness Review (RRR)<br/>• Post candidate metrics to Jira <code>MCO-12</code><br/>• Dynamic Timeout: <code>PROMOTION_TIMEOUT_MINUTES</code><br/>• Authorized Operator Input"}:::gateClass
    end

    subgraph TARGET ["SYSTEMS INTEGRATION LAB (SIL RPi 400)"]
        G["Stage 5: Ansible Zero-Downtime Cutover<br/>• Hardware Bus Assertions (<code>/dev/i2c-1</code>, <code>/dev/gpiomem</code>)<br/>• Pull OCI Digest & Stage Target Container<br/>• Atomic NGINX Reload (Port 8085)"]:::deployClass
        H{"Stage 7: Ingress & Health Gate<br/>Probe: <code>http://10.0.0.163:8085/health</code>"}:::deployClass
        I["Active Slot State Synchronized<br/>Standby Slot Retained in Stopped State"]:::deployClass
        
        subgraph RECOVERY ["AUTOMATED RECOVERY LADDER"]
            J["Tier 1: Single-Slot Rollback<br/>(<code>rollback.yml</code> -> Restore Prior Slot)"]:::abortClass
            K["Tier 2: Double-Fault Circuit Breaker<br/>(<code>fail_safe.yml</code> -> 503 Quarantine Mode)"]:::abortClass
            L["Tier 3: Autonomous Host Watchdog<br/>(<code>sil-watchdog.service</code> Daemon)"]:::abortClass
        end
    end

    subgraph CLOSEOUT ["AUDIT & COMPLIANCE VERIFICATION"]
        M["Post Actions: Close Audit Trail<br/>• Record Tag, SHA-256 Digest & Slot to Jira<br/>• Archive VSTest TRX & SonarQube Badges"]:::auditClass
        N["Pipeline Aborted Cleanly<br/>• Target SIL Hardware Untouched<br/>• Image Retained in Nexus for Audit"]:::abortClass
    end

    %% CONNECTIONS
    A --> B
    B --> C
    C --> D
    D --> E
    E --> F

    F -->|Authorized Sign-Off| G
    F -->|Timeout / Rejected| N

    G --> H
    H -->|Status: 200 OK| I
    I --> M

    H -->|Health Probe Failed| J
    J -->|Rollback Slot Degraded| K
    H -.->|Out-of-Band CI Failure| L

    %% -------------------------------------------------------------------------
    %% LIFECYCLE SEPARATION (DAY-0 VS DAY-2)
    %% -------------------------------------------------------------------------
    subgraph DAY0 ["DAY-0 / DAY-1 HOST COMMISSIONING (OUT-OF-BAND)"]
        Z["<code>Jenkinsfile.infra</code> / <code>provision_sil.yml</code><br/>• Broadcom I2C & GPIO Overlay Activation<br/>• Deployer Service Account & Scoped Sudoers<br/>• Register Dormant <code>sil-watchdog.service</code>"]:::rbacClass
    end
    Z -.->|Pre-Conditions Established| G
```

### Pipeline Stage & Verification Matrix

| Stage | Focus Area | Technical Mechanism | Exit Gate / Compliance Rule |
| :--- | :--- | :--- | :--- |
| **1. Traceability & Dependency Lock** | Supply Chain Security | Git log regex parsing + `dotnet restore --locked-mode` | Rejects commits lacking Jira ticket IDs; aborts on dependency drift (`NU1004`). |
| **2. Compilation & SAST** | Code Quality & Hardening | `dotnet format whitespace`/`style --verify-no-changes` + `dotnet build /p:TreatWarningsAsErrors=true` + SonarQube | Unformatted code fails; zero compiler or analyzer warnings tolerated; SonarQube Quality Gate must pass `OK`. |
| **3. Test & TRX Evidence** | V&V Verification | `dotnet test --logger "trx;LogFileName=..."` | 100% pass rate required; archives machine-readable TRX evidence for audit. |
| **4. Packaging & CVE Scan** | Attack Surface Reduction | Docker multi-stage (Ubuntu Chiseled) + Trivy Scanner | Blocks push if HIGH/CRITICAL CVEs exist in the local amd64 candidate; after the multi-arch push, GitLab re-scans the pushed digest for amd64 and arm64 before it is signed with the Vault cosign key. |
| **4.5. Release Readiness (RRR)** | Continuous Delivery | Jira API REST notification + Jenkins `input` step | Requires authorized human approval within `PROMOTION_TIMEOUT_MINUTES`. |
| **5. SIL Hardware Cutover** | Zero-Downtime Blue/Green | Ansible playbook (`deploy.yml`) + NGINX reload | Asserts `/dev/i2c-1` presence; atomic upstream reload on port `8085`. |
| **7. Ingress Verification** | Autonomous Resilience | HTTP polling + automated recovery ladder | Reverts to holding slot on failure; locks into 503 quarantine if double-faulted. |
| **Post Actions** | Regulatory Traceability | Jira Cloud REST API + workspace cleanup | Synchronizes release tag and artifact digests back to Jira ticket (`MCO-12`). |

---

## 5.1. Multi-Orchestrator Ports

**GitLab CI is the reference implementation.** The same pipeline also runs on three other orchestrators, so the project shows the same delivery logic expressed in each tool's model. Every stage's logic lives in one shared shell script under `ci/scripts/`, so all four run the same commands (see "Orchestrators are thin adapters" below).

* **Jenkins** (`Jenkinsfile` - Declarative Pipeline)
* **GitHub Actions** (`.github/workflows/mission-control-ci-cd.yml`)
* **Azure DevOps Pipelines** (`azure-pipelines.yml`)
* **GitLab CI/CD** (`.gitlab-ci.yml` using `spec:inputs`)

**When each pipeline runs.** All four share one homelab mini PC, so only one runs on every change.

| Orchestrator | Pull requests | `main` | Role | Last verified green |
|---|---|---|---|---|
| GitLab CI | n/a (`main` pushed by hand) | Full: scan by digest, Vault signing, verify, deploy | Reference | 2026-12-15 (pipeline #69, after the shared-script refactor) |
| GitHub Actions | Fast checks: audit gate, build, tests, SAST | Full, incl. Vault signing (push to main only) | PR signal + second signer | 2026-12-15 |
| Jenkins | Off (multibranch UI setting) | Weekly (Sun) + manual | Showcase port | not yet recorded |
| Azure DevOps | Off (`pr: none`) | Weekly (Sun 06:00 UTC) + manual, Vault signing on `main` | Showcase port + third signer | 2026-12-15 (after the refactor, incl. Vault signing) |

Docs-only changes don't trigger GitHub runs (`paths-ignore`). For GitLab, docs-only pushes use `git push <gitlab-remote> main -o ci.skip`; an allowlist of code paths would silently stop building new folders.


### Orchestrators are thin adapters

Each CI file does only what is specific to its tool: triggers, conditions, the approval gate, mapping its own secrets and variables to environment variables, and publishing reports. Stages 2 to 6 are each one line that calls a shared script, so a fix lands once and every tool gets it. Each script can also be run on a workstation with the same environment.

| Stage | Shared script | Notes |
| :--- | :--- | :--- |
| **1. Traceability gate** | `traceability-gate.sh` (GitLab only so far) | Fails the run if the commit has no Jira key (`MCO-XX`). Jenkins, GitHub and Azure still run their own inline check: the last stage not yet moved to the shared script |
| **2. Build, test & SAST** | `build-and-test.sh` → `in-container/dotnet-build-test.sh` | Pinned .NET builder image; ASan/UBSan + Valgrind on the native C code; `--locked-mode` restore; zero warnings; TRX + coverage; SonarQube quality gate |
| **3. Raw release** | `publish-raw.sh` | Tarball + SHA-256 to `sensor-gateway/<tool>-<build>`; plus a CycloneDX SBOM and SLSA-format provenance (commit, builder digest, run, SBOM digest); on GitLab, GitHub and Azure the manifest and the provenance are signed in Vault (`SIGN_WITH_VAULT=true`) and checked again before deploy |
| **4. Container gate** | `container-build-publish.sh` → `scan-image-digest.sh` | Trivy on the local candidate, multi-arch push as `:<release>-candidate` only, re-scan of the **pushed digest** per platform; `image.env` is written only after the scan passes |
| **4.1–4.2 Sign & verify** (GitLab, GitHub, Azure) | `vault-login.sh`, `sign-image.sh`, `promote-image.sh`, `verify-before-deploy.sh` | Same Vault transit keys, one OIDC role per tool; `:<release>` and `:latest` move to the digest only after its signature verifies; deploy is gated on what is in Nexus; Jenkins does not sign and promotes after the scan alone (see `docs/signing-and-keys.md`) |
| **5. SIL cutover** | `deploy-sil.sh ansible\|ssh` | Blue/green via Ansible, or the standalone SSH fallback |
| **6. Verify & recover** | `verify-and-recover.sh` | Probe → ZAP baseline (informational by default: reports, never blocks; `ZAP_POLICY=enforce` fails on any warning, exit 3); else rollback (exit 2, shown as a warning); else 503 fail-safe (exit 1) |
| **RRR + audit summary** | `release-report.sh rrr\|summary` | Jira comment built from each gate's real result (OFF / NOT RUN / FAILED shown as such, never a hardcoded "passed"); `summary` also writes `release-report/evidence.json` (commit, Jira key, digest, raw URL, gate results) as a CI artifact. Jenkins reports sign and verify as NOT RUN |
| **Evidence bundle** (MCO-65) | `evidence-bundle.sh`, `verify-evidence-bundle.sh` | One zip per release: `evidence.json` (full SHA, Jira key, digest, pipeline URL), every scan report, TRX, SBOMs, raw release provenance, `MANIFEST.txt` (gaps listed) and `SHA256SUMS`; signed in Vault on GitLab, GitHub and Azure, uploaded to Nexus next to the raw release. Jenkins bundles are unsigned. See `docs/evidence-bundle.md` |
| **Findings to DefectDojo** (MCO-66) | `defectdojo-push.sh`, `sonar-export.sh` | The bundle's scan reports reimported into DefectDojo (one engagement per CI tool and branch, one test per report); non-blocking, skipped until `DEFECTDOJO_API_KEY` exists. See `docs/defectdojo.md` |

Shared helpers in `ci/scripts/lib/`: `nexus-docker-login.sh` (private per-job Docker credentials), `sil-access.sh` (SSH key and Vault password on disk only while the script runs), `jira-comment.sh`, `tool-images.sh`. Third-party tool images (Ansible, ZAP, binfmt, Trivy) are pinned by version **and digest** in `ci/tool-images.conf`.

What still differs per tool, on purpose:

| | Jenkins | GitHub Actions | Azure DevOps | GitLab CI |
| :--- | :--- | :--- | :--- | :--- |
| **Approval gate** | `input` step with timeout | Environment `production-sil` | Environment approval check | `when: manual` job |
| **Secrets** | `withCredentials` (key *file*) | `secrets.*` → `env:` + OIDC (`id-token: write`) for Vault | Secret variables → `env:` + OIDC (`System.OidcRequestUri`) for Vault | Masked CI/CD variables + OIDC `id_tokens` for Vault |
| **Docker access** | Docker-out-of-Docker: passes `HOST_WORKSPACE` | Host Docker | Host Docker | Host Docker (shell runner) |
| **Degraded (exit 2)** | `unstable()` | `::warning::` | `SucceededWithIssues` | `allow_failure: exit_codes: [2]` |


```mermaid
flowchart TD
    classDef gitClass fill:#24292e,stroke:#f05032,stroke-width:2px,color:#fff;
    classDef runnerClass fill:#0f172a,stroke:#3b82f6,stroke-width:2px,color:#fff;
    classDef gateClass fill:#312e81,stroke:#f59e0b,stroke-width:2px,color:#fff;
    classDef targetClass fill:#064e3b,stroke:#059669,stroke-width:2px,color:#fff;
    classDef recoverClass fill:#450a0a,stroke:#ef4444,stroke-width:2px,color:#fff;

    subgraph TRIGGER ["SCM EVENT & AUDIT"]
        A["Git Commit / PR<br/><code>feature/MCO-30</code>"]:::gitClass --> B["Stage 1: audit-gate<br/>• Regex: <code>(?i)([A-Z]{2,10}-\d+)</code><br/>• IEEE 828 Audit Assertion"]:::gateClass
    end

    subgraph RUNNER ["SELF-HOSTED RUNNER: Ubuntu Mini PC (10.0.0.182)"]
        B --> C["Stage 2: build-and-test<br/>• Pinned <code>infrastructure/dotnet-builder</code><br/>• <code>dotnet restore --locked-mode</code><br/>• SonarQube Quality Gate (SAST)"]:::runnerClass
        C --> D["Stage 3: publish-raw-release<br/>• Ansible Tarball (.tar.gz)<br/>• SHA-256 Digest to Nexus Raw"]:::runnerClass
        C --> E["Stage 4: container-security-and-publish<br/>• BuildKit (<code>network=host</code>)<br/>• Trivy Scan (<code>--exit-code 1</code>)<br/>• Multi-Arch Push to Nexus OCI (:8082)"]:::runnerClass
    end

    subgraph PROMOTION ["V&V APPROVAL GATE"]
        D --> F{"Stage 4.5: release-review<br/>• Environment: <code>production-sil</code><br/>• Wait Timer (2m) + Manual Review"}:::gateClass
        E --> F
    end

    subgraph SIL ["SIL TARGET: Raspberry Pi 400 (10.0.0.163)"]
        F -->|Authorized Sign-Off| G["Stages 5 & 6: deploy-to-sil<br/>• Containerized Ansible (<code>deploy.yml</code>)<br/>• Dynamic Slot Toggle (Blue/Green)<br/>• Atomic NGINX Reload (:8085)"]:::targetClass
        G --> H{"Stage 7: verify-and-recover<br/>• HTTP Health Probe (:8085/health)"}:::targetClass
        H -->|HTTP 200 OK| I["Stage 8: audit-summary<br/>• Post Telemetry & Digest to Jira"]:::gateClass
        H -->|Ingress Failure| J["Phase 1: Automated Rollback<br/>(<code>rollback.yml</code> -> Fallback Slot)"]:::recoverClass
        J -->|Double Fault| K["Phase 2: 503 Fail-Safe Lockdown<br/>(<code>fail_safe.yml</code> -> Quarantine)"]:::recoverClass
    end
```
---
## 6. Immutable Custom Build Runner Infrastructure

In offline or tightly controlled environments, running dynamic package downloads (`apt-get update`, `dotnet tool install`) during every CI/CD run introduces supply-chain vulnerabilities, slows build throughput, and violates Configuration Management baselines. 

To eliminate out-of-band external dependencies, the pipeline uses a custom, pre-baked, immutable build runner image (`infrastructure/dotnet-builder`) stored directly in our private Sonatype Nexus registry.

### Build Runner Specification (`infra/builder/Dockerfile`)

```dockerfile
# Pinned OS distribution base: Ubuntu Noble (24.04 LTS) for glibc stability
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble

ENV DEBIAN_FRONTEND=noninteractive \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    PATH="/usr/local/bin:${PATH}"

# Pre-install Java 21 LTS headless runtime required by SonarScanner CLI
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends openjdk-21-jre-headless \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Install pinned dotnet-sonarscanner into the global system binary path (/usr/local/bin)
# Ensures availability across arbitrary user IDs and non-login shell execution contexts
RUN dotnet tool install --tool-path /usr/local/bin dotnet-sonarscanner --version 9.0.1 \
    && chmod +x /usr/local/bin/dotnet-sonarscanner
```

### Build & Publication Workflow
```bash
# Build and tag with explicit immutable versioning:
docker build -t nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar9.0.1-r1 docker/build-agent/

# Verify tool availability:
docker run --rm nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar9.0.1-r1 dotnet-sonarscanner --version

# Publish to private Nexus OCI registry:
docker push nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar9.0.1-r1
```

---

## 7. DevSecOps, Supply Chain Governance & Threat Model

Security is built into the build and delivery lifecycle rather than applied as a post-build audit. This is a homelab design, not a certified or assessed system.
### The Architecture & Threat Matrix
| Security Tier | Threat Vector Mitigated | Technical Enforcement Mechanism | Impact |
| :--- | :--- | :--- | :--- |
| **Supply Chain & Feeds** | Dependency confusion, package poisoning, public feed tampering | `<packageSourceMapping>` in `nuget.config` routing `*` strictly to authenticated Nexus hosted repo (`:8081`). | Prevents NuGet packages from resolving against public feeds (dependency confusion). |
| **Dependency Integrity** | Transitive drift, unvetted minor updates | `packages.lock.json` + `dotnet restore --locked-mode` in `Directory.Build.props` (fails on `NU1004`). | Guarantees bit-for-bit cryptographic SHA-512 package reproducibility across all runners. |
| **Static Code Analysis** | Code smells, unhandled async faults, insecure patterns | Roslyn analyzers + `dotnet-sonarscanner` with synchronous gating (`sonar.qualitygate.wait=true`). | Enforces zero compiler warnings (`/p:TreatWarningsAsErrors=true`) and automated quality gate halts. |
| **Native Memory Safety** | Heap/stack buffer overflows, undefined behavior, memory leaks in native `.so` bindings | GCC `-fsanitize=address,undefined` (`ASan`/`UBSan`) and `valgrind --error-exitcode=1` gates on `libsensor_hal.so`. | Prevents memory corruption and resource leaks in C/C++ Hardware-in-the-Loop (HIL) sensor drivers before packaging. |
| **Container Hardening** | Shell escape, lateral movement, root escalation | Ubuntu Chiseled base (`aspnet:10.0-noble-chiseled`) executing under unprivileged `$APP_UID`. | Distroless attack surface reduction: zero shells (`/bin/sh`), zero package managers (`apt`). |
| **Vulnerability Gating** | Known CVEs and hardcoded secrets | Aquasec Trivy scanning container layers with `--exit-code 1 --severity HIGH,CRITICAL`. | Hard build-breaking gate blocking vulnerable artifacts from entering private OCI registries. |
| **Credential Protection** | Process table snooping (`ps aux`, `/proc/<pid>/cmdline`) | AES-256 Ansible Vault (`vault.yml`) + ephemeral configuration buffers securely shredded (`shred -u -z`). | Prevents credential leakage across multi-tenant runner kernels and transient memory dumps. |
| **Delivery Authorization** | Uncoordinated target modification | Stage 4.5 Release Readiness Review (RRR) gate with bounded timeout (`PROMOTION_TIMEOUT_MINUTES`). | Prevents automated CI merges from clobbering active V&V / SIL hardware test sequences. |

### 7.1. Solution-Wide Deterministic Configuration (`Directory.Build.props`)
```xml
<Project>
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <LangVersion>latest</LangVersion>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>

    <!-- Controlled Goods Baseline: Zero Compiler Warning Tolerance -->
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>

    <!-- SAST & Roslyn Code Analysis -->
    <EnableNETAnalyzers>true</EnableNETAnalyzers>
    <AnalysisLevel>latest-all</AnalysisLevel>
    <AnalysisMode>AllEnabledByDefault</AnalysisMode>
    <EnforceCodeStyleInBuild>true</EnforceCodeStyleInBuild>

    <!-- Supply Chain Security Audit (NuGet SCA) -->
    <NuGetAudit>true</NuGetAudit>
    <NuGetAuditMode>all</NuGetAuditMode>
    <NuGetAuditLevel>low</NuGetAuditLevel>
    <WarningsAsErrors>$(WarningsAsErrors);NU1901;NU1902;NU1903;NU1904</WarningsAsErrors>
    <NoWarn>$(NoWarn);NU1803</NoWarn>

    <!-- Immutability & Deterministic Restores -->
    <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>
    <RestoreLockedMode Condition="'$(ContinuousIntegrationBuild)' == 'true' Or '$(CI)' == 'true'">true</RestoreLockedMode>
    <Deterministic>true</Deterministic>
    <ContinuousIntegrationBuild Condition="'$(ContinuousIntegrationBuild)' == 'true' Or '$(CI)' == 'true'">true</ContinuousIntegrationBuild>

    <!-- Embedded Debug Symbols for Linux Core Dump Triage -->
    <DebugType>embedded</DebugType>
    <DebugSymbols>true</DebugSymbols>
    <AutoGenerateBindingRedirects>false</AutoGenerateBindingRedirects>
  </PropertyGroup>
</Project>
```

### 7.2. Private Package Source Mapping (`nuget.config`)
```xml
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="nexus-hosted-nuget" 
         value="http://10.0.0.182:8081/repository/nuget-group/index.json" 
         allowInsecureConnections="true" />
  </packageSources>

  <packageSourceMapping>
    <packageSource key="nexus-hosted-nuget">
      <package pattern="*" />
    </packageSourceMapping>
  </packageSourceMapping>
</configuration>
```

### 7.3. Hardened Distroless Packaging (`Dockerfile`)
```dockerfile
# Stage 1: Build & Publish via .NET SDK
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble AS build
WORKDIR /src

COPY Directory.Build.props nuget.config ./
COPY src/MissionControl.Api/MissionControl.Api.csproj src/MissionControl.Api/
COPY src/MissionControl.Api/packages.lock.json src/MissionControl.Api/

RUN dotnet restore src/MissionControl.Api/MissionControl.Api.csproj \
    --configfile nuget.config \
    --locked-mode

COPY src/MissionControl.Api/ src/MissionControl.Api/
WORKDIR /src/src/MissionControl.Api
RUN dotnet publish MissionControl.Api.csproj \
    -c Release \
    --no-restore \
    -o /app/publish \
    /p:ContinuousIntegrationBuild=true \
    /p:UseAppHost=false

# Stage 2: Distroless Hardened Runtime (Ubuntu Chiseled)
FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled AS final
WORKDIR /app

USER $APP_UID

COPY --from=build --chown=$APP_UID:$APP_UID /app/publish .

ENV ASPNETCORE_HTTP_PORTS=8080 \
    DOTNET_EnableDiagnostics=0 \
    DOTNET_CLI_TELEMETRY_OPTOUT=1

EXPOSE 8080
ENTRYPOINT ["dotnet", "MissionControl.Api.dll"]
```


---

## 8. Blue/Green Zero-Downtime Deployment Engine

### Dynamic Slot Topology Calculation (`ansible/roles/blue_green/tasks/main.yml`)
```yaml
# ==============================================================================
# PHASE 1: DISCOVERY & QUARANTINE RECOVERY
# ==============================================================================
- name: Read current active deployment slot from baseline file
  ansible.builtin.slurp:
    src: "{{ app_base_dir }}/active_slot"
  register: active_slot_raw

- name: Normalize active slot state and detect quarantine
  ansible.builtin.set_fact:
    raw_slot: "{{ active_slot_raw.content | b64decode | trim }}"

- name: Evaluate deployment recovery posture
  ansible.builtin.set_fact:
    is_quarantined: "{{ raw_slot not in ['blue', 'green'] }}"
    current_slot: "{{ 'none' if (raw_slot not in ['blue', 'green']) else raw_slot }}"
    target_slot: "{{ 'blue' if (raw_slot not in ['blue', 'green']) else ('green' if raw_slot == 'blue' else 'blue') }}"

- name: Set dynamic slot port mappings safely
  ansible.builtin.set_fact:
    current_port: "{{ slots[current_slot].port if not is_quarantined else 0 }}"
    target_port: "{{ slots[target_slot].port }}"

- name: Inspect Docker bridge network to dynamically resolve Gateway IP
  community.docker.docker_network_info:
    name: bridge
  register: docker_bridge_info

- name: Assign dynamic Docker gateway IP
  ansible.builtin.set_fact:
    docker_gw_ip: "{{ docker_bridge_info.network.IPAM.Config[0].Gateway }}"
```

### Ingress Upstream Template (`gateway.conf.j2`)
```nginx
upstream mission_control_backend {
    server {{ docker_gw_ip }}:{{ target_port }} max_fails=3 fail_timeout=5s;
    keepalive 32;
}

server {
    listen {{ ingress_port }} default_server;
    server_name _;

    proxy_connect_timeout 2s;
    proxy_read_timeout 5s;
    proxy_send_timeout 2s;

    location /health {
        proxy_pass http://mission_control_backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        access_log off;
    }

    location / {
        proxy_pass http://mission_control_backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
}
```

---

## 9. Hardware-in-the-Loop (HIL) Pre-Flight Gating

```yaml
# ==============================================================================
# PHASE 0: HARDWARE-IN-THE-LOOP (HIL) SENSOR & HOST PRE-FLIGHT DIAGNOSTICS
# ==============================================================================
- name: Probe required hardware bus device nodes
  ansible.builtin.stat:
    path: "{{ item }}"
  loop:
    - "/dev/i2c-1"
    - "/dev/gpiomem"
  register: hil_devices_probe

- name: Gate deployment on physical device node availability
  ansible.builtin.assert:
    that:
      - item.stat.exists
    fail_msg: "CRITICAL HIL FAILURE: Hardware device [{{ item.item }}] is not bound on the target node."
    success_msg: "Hardware device [{{ item.item }}] present and bound."
  loop: "{{ hil_devices_probe.results }}"
  loop_control:
    label: "{{ item.item }}"

- name: Inspect target node disk capacity on deployment partition (/opt)
  ansible.builtin.shell: "df --output=avail -k /opt | tail -n 1"
  register: opt_avail_kb
  changed_when: false
  become: no

- name: Gate deployment if target filesystem free space is below threshold (< 1GB)
  ansible.builtin.assert:
    that:
      - (opt_avail_kb.stdout | trim | int) >= 1048576
    fail_msg: "CRITICAL: Target node /opt partition has less than 1GB free (Available: {{ opt_avail_kb.stdout | trim }} KB)."
    success_msg: "Disk capacity verified: {{ (opt_avail_kb.stdout | trim | int / 1024) | round(2) }} MB available on /opt."

- name: Probe CPU thermal envelope on target embedded hardware (Broadcom/ARM/x86)
  ansible.builtin.shell: |
    if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
      cat /sys/class/thermal/thermal_zone0/temp
    elif command -v vcgencmd >/dev/null 2>&1; then
      vcgencmd measure_temp | grep -o -E '[0-9.]+' | awk '{print $1 * 1000}'
    else
      echo "45000"
    fi
  register: host_temp_raw
  changed_when: false
  become: no

- name: Gate deployment if node thermal limit is exceeded (> 75°C)
  ansible.builtin.assert:
    that:
      - (host_temp_raw.stdout | trim | int) <= 75000
    fail_msg: "CRITICAL: Thermal throttling danger! Node temperature is {{ (host_temp_raw.stdout | trim | int / 1000) | round(1) }}°C. Threshold is 75°C."
    success_msg: "Thermal envelope nominal: {{ (host_temp_raw.stdout | trim | int / 1000) | round(1) }}°C."
```

---

## 10. Autonomous Fail-Safe & Watchdog Engine

### Autonomous Node Watchdog (`/opt/mission-control/bin/sil-watchdog.sh`)
```bash
#!/usr/bin/env bash
set -euo pipefail

APP_BASE="/opt/mission-control"
ACTIVE_SLOT_FILE="${APP_BASE}/active_slot"
NGINX_CONF="${APP_BASE}/nginx/conf.d/gateway.conf"
PROBE_URL="http://127.0.0.1:8085/health"
MAX_FAILURES=3
CHECK_INTERVAL_SEC=5
TRIAGE_DIR="${APP_BASE}/triage"

PORT_blue=5001
PORT_green=5002

log() {
    echo "[$(date -u +'%Y-%m-%dT%H:%M:%SZ')] [WATCHDOG] $*"
}

engage_critical_stop() {
    local incident_dir="${TRIAGE_DIR}/watchdog-doublefault-$(date +%s)"
    log "CRITICAL: Fallback slot failed readiness! Engaging forensic fail-safe lockdown..."
    mkdir -p "${incident_dir}"

    docker logs --tail 200 mc-blue > "${incident_dir}/mc-blue.log" 2>&1 || true
    docker logs --tail 200 mc-green > "${incident_dir}/mc-green.log" 2>&1 || true
    docker logs --tail 200 mc-proxy > "${incident_dir}/mc-proxy.log" 2>&1 || true
    dmesg -T | tail -n 150 > "${incident_dir}/dmesg.log" 2>&1 || true
    ss -tlpn > "${incident_dir}/sockets.log" 2>&1 || true

    cat << 'NGINX_FAIL' > "${NGINX_CONF}"
server {
    listen 8085 default_server;
    server_name _;

    location / {
        default_type application/json;
        add_header Retry-After 300 always;
        return 503 '{"status":"CRITICAL_STOP","error":"SIL Node Quarantined by Local Watchdog. Both application slots degraded."}\n';
    }

    location /health {
        default_type text/plain;
        return 503 'Maintenance Mode - Watchdog Quarantined\n';
    }
}
NGINX_FAIL

    docker exec mc-proxy nginx -s reload || true
    docker stop mc-blue mc-green 2>/dev/null || true
    echo "quarantined_double_fault" > "${ACTIVE_SLOT_FILE}"
    exit 2
}

trigger_local_rollback() {
    local failed_slot="$1"
    local fallback_slot="green"
    local fallback_port=${PORT_green}

    if [[ "${failed_slot}" == "green" ]]; then
        fallback_slot="blue"
        fallback_port=${PORT_blue}
    fi

    log "ALERT: Slot [${failed_slot}] degraded. Initiating autonomous rollback to [${fallback_slot}]..."

    docker start "mc-${fallback_slot}" || engage_critical_stop

    local ready=0
    for attempt in {1..10}; do
        if curl -s -f --connect-timeout 2 --max-time 3 "http://127.0.0.1:${fallback_port}/health" >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 1
    done

    if [[ ${ready} -ne 1 ]]; then
        log "ERROR: Standby container mc-${fallback_slot} failed internal readiness probe on port ${fallback_port}."
        engage_critical_stop
    fi

    local docker_gw
    docker_gw=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')

    cat << NGINX_CONF_OUT > "${NGINX_CONF}"
upstream mission_control_backend {
    server ${docker_gw}:${fallback_port} max_fails=3 fail_timeout=5s;
    keepalive 32;
}

server {
    listen 8085 default_server;
    server_name _;

    proxy_connect_timeout 2s;
    proxy_read_timeout 5s;
    proxy_send_timeout 2s;

    location /health {
        proxy_pass http://mission_control_backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        access_log off;
    }

    location / {
        proxy_pass http://mission_control_backend;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }
}
NGINX_CONF_OUT

    docker exec mc-proxy nginx -t
    docker exec mc-proxy nginx -s reload

    echo "${fallback_slot}" > "${ACTIVE_SLOT_FILE}"
    docker stop "mc-${failed_slot}" 2>/dev/null || true
    log "SUCCESS: Autonomous rollback completed. Slot [${fallback_slot}] is now active."
}

consecutive_failures=0
log "Watchdog supervisor active on target node. Monitoring ${PROBE_URL} every ${CHECK_INTERVAL_SEC}s..."

while true; do
    if [[ ! -f "${ACTIVE_SLOT_FILE}" ]]; then
        sleep "${CHECK_INTERVAL_SEC}"
        continue
    fi

    active_slot=$(cat "${ACTIVE_SLOT_FILE}" | tr -d '[:space:]')

    if [[ "${active_slot}" == "quarantined_double_fault" ]]; then
        sleep "${CHECK_INTERVAL_SEC}"
        continue
    fi

    if curl -s -f --connect-timeout 2 --max-time 4 "${PROBE_URL}" > /dev/null 2>&1; then
        consecutive_failures=0
    else
        consecutive_failures=$((consecutive_failures + 1))
        log "WARNING: Probe failed (${consecutive_failures}/${MAX_FAILURES}) for slot [${active_slot}]."

        if [[ ${consecutive_failures} -ge ${MAX_FAILURES} ]]; then
            log "THRESHOLD EXCEEDED: Health checks failed consecutively."
            trigger_local_rollback "${active_slot}"
            consecutive_failures=0
        fi
    fi

    sleep "${CHECK_INTERVAL_SEC}"
done
```

---

## 11. Configuration Control & Audit Compliance

### 1. Process-Table Secret Masking via Ansible Vault
To prevent secrets from leaking into `/proc/<pid>/cmdline` or `ps aux`, secrets are committed encrypted via AES-256 in `ansible/group_vars/sil_nodes/vault.yml`:

```yaml
vault_nexus_user: !vault |
          $ANSIBLE_VAULT;1.1;AES256
          31363632363737383232386161323832346633653139333939396365316434316134633333393433
vault_nexus_pass: !vault |
          $ANSIBLE_VAULT;1.1;AES256
          62386337633235313838383333363435343564613532653232313364376536343531353264666632
```

Secrets are passed strictly via `--vault-password-file` referencing an ephemeral, user-restricted file (`chmod 600`) trapped for secure shredding:
```bash
shred -u -z -v -n 3 ./vault_pass_tmp
```

### 2. Jira Closed-Loop Audit Integration (`Jenkinsfile`)
```bash
AUTH_B64=$(printf "%s:%s" "${JIRA_USER}" "${JIRA_TOKEN}" | base64 | tr -d '\n')
CURL_CONF=$(mktemp)
chmod 600 "${CURL_CONF}"
echo "header = \"Authorization: Basic ${AUTH_B64}\"" > "${CURL_CONF}"
trap 'rm -f "${CURL_CONF}"' EXIT INT TERM

curl -s -f -X POST \
  -K "${CURL_CONF}" \
  -H "Accept: application/json" \
  -H "Content-Type: application/json" \
  -d "{\"body\": \"BASELINE DEPLOYMENT HALTED: Build [#${BUILD_NUMBER}] failed smoke test. SIL node placed in Fail-Safe Lock.\"}" \
  "${JIRA_API_ENDPOINT}/${JIRA_KEY}/comment"
```



---

## 12. Verification & Validation Runbook

### Clean Automated Pipeline Run
```bash
# Trigger Jenkins pipeline via Webhook or CLI
# Parameters:
#   BUILD_SCAN_TEST_ENABLE  = true
#   RUN_IMAGE_VULN_SCAN     = true
#   TARGET_TAG              = 50-b5b1f1e
```

### Simulating Automated Ingress Rollback
```bash
# 1. Update Jenkinsfile Stage 7 to probe a deliberately failing path:
curl --fail --retry 3 --retry-delay 2 --max-time 5 http://10.0.0.163:8085/healthx

# 2. Pipeline catches error code 22, runs ansible/rollback.yml,
# restores fallback slot, reloads NGINX, and marks build UNSTABLE.
```

### Simulating Double-Fault Node Quarantine
```bash
# 1. Sabotage standby container mc-green on target node:
docker rm -f mc-green && docker run -d --name mc-green alpine sleep 3600

# 2. Terminate active container mc-blue:
docker stop mc-blue

# 3. Watchdog or Pipeline catches double failure, runs fail_safe.yml,
# deploys 503 Maintenance Ingress, and logs dumps to /opt/mission-control/triage/.
```

---
## 13. Systems Integration Lab (SIL) Hardware Troubleshooting & RCA Matrix

During the commissioning and verification of the physical testbed (Lenovo ThinkPad WSL2 workstation, Ubuntu Mini PC CI controller, and Raspberry Pi 400 ARM64 SIL target node), several low-level kernel, networking, and supply-chain anomalies were diagnosed and resolved. The matrix below documents the root cause analysis (RCA) and automated engineering mitigations applied under IEEE 828 configuration control.

| Subsystem / Layer | Observed Anomaly / Symptom | Root Cause Analysis (RCA) | Engineering Remediation | V&V Automated Prevention Gate |
| :--- | :--- | :--- | :--- | :--- |
| **Network / Ingress** | `curl: (28) Connection timed out` on port `80` while container proxy was active. | Stale K3s / Flannel CNI `iptables` rules in the host kernel's `PREROUTING` and `FORWARD` chains were intercepting inbound physical NIC traffic (`wlan0`) before Docker bridge routing. | Executed full host CNI teardown (`flush-cni.sh`), unlinked `cni0`/`flannel.1` interfaces, flushed filter/NAT tables, and migrated ingress proxy to unprivileged high port `8085`. | Ansible role checks port binding availability and verifies default filter policies prior to proxy container launch. |
| **Orchestration / Ansible** | Deployment cutover failed with `Cannot create container when image is not specified!` | Ansible `community.docker.docker_container` with `state: stopped` attempts container creation if the container does not already exist in daemon memory. | Added dynamic pre-flight inspection tasks via `community.docker.docker_container_info` to evaluate container existence prior to invoking state transitions. | Idempotent task execution gated on container state registered facts in `ansible/roles/blue_green/tasks/main.yml`. |
| **Fault Recovery Ladder** | Automated rollback failed with `Errno 111 Connection refused` during health probe. | Application slot container was bound strictly to the Docker bridge gateway (`172.17.0.1:5002`), while the rollback verification task probed localhost (`127.0.0.1:5002`). | Unified container socket bindings to `0.0.0.0:{{ target_port }}:8080` and standardized internal health verification probes across both active and holding slots. | `ansible/rollback.yml` and `deploy.yml` share synchronized group variables for slot port assignments. |
| **State Machine Governance** | Ansible crashed with `dict has no attribute 'quarantined_double_fault'` on post-incident deploy. | When double-fault lockdown engages, `/opt/mission-control/active_slot` is written as `quarantined_double_fault`. Standard blue/green toggle logic attempted to query `slots['quarantined_double_fault']`. | Implemented recovery state detection in Phase 1 of `main.yml`: if active state is not `blue` or `green`, the pipeline enters `QUARANTINE_RECOVERY` mode and forces a clean baseline onto `blue`. | Automated state normalization task in Ansible handling clean-slate recoveries without manual operator intervention. |
| **Hardware Bus (HIL)** | Deployment gated with `CRITICAL HIL FAILURE: Hardware device [/dev/i2c-1] is not bound`. | Broadcom I2C bus controller was disabled in GPU boot firmware (`config.txt`), leaving character device node uninstantiated by `udev`. | Applied dynamic kernel device tree overlay (`sudo dtoverlay i2c1`), loaded `i2c-dev` module, and added non-root group permissions (`usermod -aG i2c deployer`). | Ansible Phase 0 Hardware-in-the-Loop assertions verify device nodes and system thermals before application staging. |
| **Dependency Governance** | Solution compilation failed with `NU1004: The packages lock file is inconsistent`. | Adding new test package references altered the dependency graph while `RestoreLockedMode=true` was active during a CI compilation run. | Disassociated lockfile generation from CI builds. Established strict workflow: local `--force-evaluate` updates with `RestoreLockedMode=false`, followed by git commit and locked CI verification. | Jenkins Stage 2 enforces `--locked-mode` to block unapproved package drift from entering private registries. |
| **Build Agent Runtime** | SAST execution halted with `bash: dotnet-sonarscanner: command not found`. | `dotnet tool install --global` installs tools to `/root/.dotnet/tools`. Jenkins executed the container with `-e HOME=/tmp`, disconnecting the execution `$PATH` from the binary location. | Rebuilt builder image installing tools via `--tool-path /usr/local/bin`, ensuring universal visibility across all user namespaces and custom `$HOME` overrides. | Pinned builder image (`dotnet-builder:10.0-jdk21-sonar9.0.1-r1`) verified via container integration smoke test prior to registry push. |
| **Process-Table Security** | Sensitive registry and Jira tokens potentially visible via `ps aux` and `/proc/<pid>/cmdline`. | Command-line CLI flags (`-e nexus_pass=...` and `curl -u user:token`) leak plaintext arguments to host process tables in multi-tenant environments. | Migrated Ansible secrets to AES-256 encrypted Ansible Vault files and Jira calls to ephemeral `curl -K` configuration files shredded (`shred -u -z`) after use. Nexus uploads still use `curl -u` and are being moved to `curl -K`. | Jenkins credential file bindings passed via `--vault-password-file` instead of command-line arguments. |
| **CI/CD / GitHub Actions** | BuildKit multi-arch push failed with `dial tcp: lookup nexus.homelab.local: no such host`. | GitHub's `setup-buildx-action` spawns BuildKit inside an isolated container daemon that ignores host `/etc/hosts` and queries public upstream DNS (`64.71.255.204:53`). | Configured `driver-opts: network=host` on `setup-buildx-action`, allowing BuildKit to share the host network stack and resolve private homelab hostnames. | BuildKit resolves the private homelab registry without falling back to public DNS. |
| **CI/CD / GitHub Actions** | Docker push aborted with `http: server gave HTTP response to HTTPS client`. | Docker BuildKit strictly enforces TLS/HTTPS for registry endpoints by default, whereas the homelab Nexus registry serves plain HTTP on `:8082`. | Injected `buildkitd-config-inline` specifying `[registry."nexus.homelab.local:8082"] http = true` and `insecure = true`. | Automated BuildKit daemon configuration committed to pipeline-as-code. |
| **Runtime Security / POSIX** | SonarScanner halted with `Win32Exception (13): Permission denied` during execution. | Global tools installed as `root` in base image lacked execute (`+x`) permissions across other UID namespaces when container was invoked as an unprivileged user. | Enforced recursive world-executable permissions (`chmod -R a+rx /usr/local/bin/.store`) in the runner startup script. | Pre-flight permission assertion in builder container prevents non-root execution failures. |
| **Runner Workspace Hygiene** | `actions/checkout@v4` threw `EACCES: permission denied` attempting to clean repo. | Previous container run under `root` wrote intermediate `/obj/` and `/bin/` files that the unprivileged host runner user (`chand`) could not unlink. | Added pre-exit ownership synchronization (`chown -R $(id -u):$(id -g) /workspace`) at the end of the containerized build stage. | Eliminates workspace contamination across multi-stage pipeline executions. |
---

## 14. CI/CD Control Plane Provisioning (Infrastructure-as-Code)

The core delivery toolchain (Jenkins DooD, Sonatype Nexus OSS, SonarQube, Vault) runs as containers on the Mini PC.

* **Current state (honest):** SonarQube (26.12 Community Build on PostgreSQL) and Vault run from compose: [`infra/control-plane/docker-compose.yml`](infra/control-plane/docker-compose.yml) (`sonar-db`, `sonarqube` only) and [`infra/vault/compose.yml`](infra/vault/compose.yml). Dependency-Track has its own [`infra/dependency-track/compose.yml`](infra/dependency-track/compose.yml) (MCO-61; running on the mini PC, UI login checked). DefectDojo has its own [`infra/defectdojo/compose.yml`](infra/defectdojo/compose.yml) (MCO-66; tested in a disposable container, not yet started on the mini PC). Jenkins and Nexus still run as individually started `docker run` containers; their compose services are the target definition and have **not yet been applied**. Migration continues one service at a time, Nexus last.
* **Daemon Interop:** Jenkins executes via mounted `/var/run/docker.sock` to spin up ephemeral `.NET` compilation runners and Ansible deployment containers without polluting the host OS.
* **Runbook:** [`docs/infra-provisioning.md`](docs/infra-provisioning.md) describes the target compose deployment and the migration steps.

---
## 15. Engineering Standards & Methodologies

* **Configuration Management:** IEEE 828-2012 / EIA-649 Standards for Configuration Baselines.
* **Static Code Analysis:** SonarQube Clean Architecture / Roslyn Code Analysis Rules (`CA1861`, `CA1852`).
* **Container Security:** CIS Docker Benchmark & NIST SP 800-190 Container Security Guidelines.
* **Infrastructure as Code:** Idempotent Ansible Core Collections (`community.docker`, `ansible.posix`).
