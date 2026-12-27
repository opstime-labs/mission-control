# Architecture

Three machines on a home network, plus cloud-hosted Git, CI control planes and Jira. All release jobs run on self-hosted runners inside the network, because they need Nexus, Vault, SonarQube and the Raspberry Pi. Exposing those services to hosted runners would be the worse trade.

```mermaid
flowchart TB
    subgraph CLOUD["Cloud"]
        GIT["GitHub and GitLab<br/>source, CI control"]
        JIRA["Jira<br/>work items"]
    end
    subgraph CI["Mini PC: CI and platform services"]
        RUN["Self-hosted runners"]
        VAULT["Vault<br/>signing keys"]
        NEXUS["Nexus<br/>images, releases, NuGet"]
        SONAR["SonarQube"]
        FIND["DefectDojo and<br/>Dependency-Track"]
        K3S["K3s control plane<br/>Argo CD, Kyverno"]
    end
    subgraph PI["Raspberry Pi 400: integration target"]
        POD["K3s pod<br/>(default)"]
        PROXY["NGINX"] --> SLOTS["Blue and green slots<br/>(Ansible)"]
        WATCH["Watchdog"] -. "probes" .-> PROXY
    end
    GIT -- "jobs" --> RUN
    RUN -- "key lookup, results" --> JIRA
    RUN --> SONAR
    RUN -- "sign request" --> VAULT
    RUN -- "push, verify" --> NEXUS
    RUN -- "findings" --> FIND
    RUN -- "commit the digest" --> GIT
    GIT -- "deploy branch" --> K3S
    K3S --> POD
    RUN -- "Ansible, by choice" --> SLOTS
    NEXUS -- "pull by digest" --> POD
    NEXUS -- "pull by digest" --> SLOTS
```

CodeQL is the exception: it runs on GitHub-hosted runners and needs no homelab service.

## Machines

| Machine | Role | Runs |
| :--- | :--- | :--- |
| Laptop (WSL2, Ubuntu 24.04) | Development and first-time provisioning | Git, Ansible |
| Mini PC (Ryzen 7, 32 GB, Ubuntu) | CI and platform services | Runners, Jenkins, Nexus, SonarQube, Vault, Dependency-Track, DefectDojo, K3s control plane with Argo CD and Kyverno |
| Raspberry Pi 400 (4 GB, ARM64) | Systems integration lab (SIL) target | K3s agent; Docker, NGINX, two app slots, watchdog |

## The application

| Part | What it is |
| :--- | :--- |
| `src/MissionControl.Api` | .NET 10 web API: health endpoints and two sensor endpoints |
| `src/native` | C library called through P/Invoke. It checks that the I2C device opens and returns fixed, simulated values, also as JSON written with [cJSON](native-dependencies.md) |
| `Dockerfile` | Multi-stage build to an Ubuntu Chiseled image: no shell, no package manager, non-root user |

The app is small on purpose. The pipeline around it is the project.

## Repository layout

| Path | Content |
| :--- | :--- |
| `.gitlab-ci.yml`, `.github/workflows/`, `azure-pipelines.yml`, `Jenkinsfile` | The four pipelines |
| [`ci/scripts/`](../ci/scripts/) | One shared script per stage |
| `ci/tests/` | Local tests for those scripts |
| `ci/keys/`, `ci/tool-images.conf` | Pinned public keys and SSH host key; tool images pinned by digest |
| `src/`, `tests/` | Service, C library, unit tests, planted-bug benchmark |
| `ansible/` | Pi provisioning, blue/green deploy, rollback, fail-safe |
| `infra/` | [K3s deploy target](k3s-deployment.md) with Argo CD and Kyverno, and homelab platform: runners, builder image, Vault, Nexus, SonarQube, Dependency-Track, DefectDojo, metrics dashboard |

## Platform services

SonarQube, Vault, Dependency-Track and DefectDojo run from compose files under `infra/`. Jenkins still runs as a separately started container; its compose service is the target and has not been applied. Nexus gets its own compose file with [TLS in front](nexus-tls.md) (MCO-95). See [control plane setup](infra-provisioning.md). The [security metrics dashboard](security-metrics.md) (Grafana) reads from DefectDojo's database, the evidence bundles in Nexus and GitLab's API.
