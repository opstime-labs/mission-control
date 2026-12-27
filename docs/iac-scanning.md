# IaC misconfiguration scanning (MCO-49)

Secret scanning finds credentials. This scan finds **misconfigurations** in infrastructure files
(for example a container image that runs as root). Tool: Trivy `config`, same pinned image as the
container scans (`TRIVY_IMAGE` in `ci/tool-images.conf`, 0.77.0).

## 1. Coverage: what is and is not scanned

Checked against the Trivy docs and a local run on 2026-12-18.

| Files in this repo | Scanned? | Why |
|---|---|---|
| `Dockerfile`, `infra/builder/Dockerfile` | **Yes** | Trivy's Docker checks (27 checks per file) |
| `infra/k3s/**/*.yaml` | **Yes** (MCO-87) | Trivy's Kubernetes checks: pod hardening, RBAC. Not the image: the manifest holds a placeholder for it. Not Argo CD and Kyverno themselves: their manifests are downloaded at install time and checked by SHA-256 |
| `infra/control-plane/docker-compose.yml` | **No** | Docker Compose is not a Trivy config type |
| `ansible/**` | **No** (in practice) | Trivy's Ansible support only checks cloud modules (AWS S3); this repo has none |
| CI files, shell scripts | No | Not IaC types; covered by review and the secret scan |

Do not claim Compose or Ansible misconfiguration coverage. Closing that gap needs another tool
(for example KICS or Checkov), checked for real rule coverage before adding it.

## 2. First scan: findings and decisions

| ID | Severity | File | Decision |
|---|---|---|---|
| DS-0002 (no non-root `USER`) | HIGH | `infra/builder/Dockerfile` | **Fixed** (MCO-73), after being accepted at first. `build-and-test.sh` runs the build as the CI user, and the image defaults to the non-root `$APP_UID` from r6 on. |
| DS-0026 (no `HEALTHCHECK`) | LOW | `Dockerfile` | Below the gate. The runtime image is chiseled (no shell or curl), so an in-image `HEALTHCHECK` command cannot run; health is probed from outside (Ansible blue-green probe, `verify_and_recover`). |
| DS-0026 (no `HEALTHCHECK`) | LOW | `infra/builder/Dockerfile` | Below the gate. Short-lived build container, not a service. |

The deployed image (`./Dockerfile`) passes all HIGH/CRITICAL checks: it runs as non-root `$APP_UID`.

Kubernetes manifests (2026-12-24, MCO-87): no HIGH or CRITICAL. Three findings below the gate, left open on purpose:

| ID | Severity | Why it stays |
|---|---|---|
| KSV-0048 (role may change workloads) | MEDIUM | Deploying is what Argo CD is for (until MCO-93, the CI account). It is limited to DaemonSets in one namespace, and the image and signature policies limit what they can run |
| KSV-0020, KSV-0021 (user and group id below 10000) | LOW | 1654 is the non-root user of the .NET chiseled images, and it owns the application files |

## 3. The gate

`ci/scripts/scan/iac-scan.sh`, called by all four pipelines before the build, next to the secret scan:

- GitLab: job `iac_scan` (stage `audit`); `build_and_test` needs it.
- GitHub Actions: job `iac-scan`; `build-and-test` requires it to succeed.
- Azure DevOps: job `IacScan` in stage `AuditGate`.
- Jenkins: Stage 1, before the docs-only skip.

Behaviour, in two passes so nothing is hidden in the job log:

1. **Full report** (not gating): every severity, ignore file not applied. Accepted and LOW findings
   (the three in section 2) are printed here.
2. **Gate**: fails on any HIGH/CRITICAL misconfiguration not accepted in `.trivyignore.yaml`.

Reports (CI artifact `iac-scan/`, kept 30 days): `iac-full.json` (machine-readable, all
findings), `iac-full.txt` (same as a text table), `iac-full.html` (Trivy's HTML template, open in a
browser) and `iac-gate.txt` (what the gate checked).

The log line `ERROR [misconfig] Falling back to embedded checks` is expected: with
`--skip-check-update` and no cache, Trivy uses the checks built into the pinned binary.
`--skip-check-update` uses the checks built into the pinned Trivy version, so the same commit gives
the same result, and the container runs with `--network none`, a read-only workspace and the CI user.
An accepted finding needs a `statement` and an `expired_at` date, so exceptions are reviewed again.

Test: `ci/tests/iac-scan-test.sh` (repo passes with no accepted finding; a new Dockerfile
without a non-root `USER` fails; accepting it passes, and the full report still shows it).
