# DefectDojo: every scanner's findings in one place (MCO-66)

Each pipeline run already writes its scan reports into the signed evidence bundle (`docs/evidence-bundle.md`).
That bundle is the record of **one run**. DefectDojo is the working view **across runs**: which findings
are new, which were fixed (closed automatically), which came back, and who is triaging them.

| | Evidence bundle (MCO-65) | DefectDojo (MCO-66) |
|---|---|---|
| Scope | One run, one release | Every run, every CI tool, over time |
| Form | Signed zip in Nexus + `index.html` + run page summary | Database with a web UI and API |
| Role | Audit record (what ran, what it found) | Triage: dedupe, false positives, risk acceptance, history |
| Changed by MCO-66 | **No** (same zip, `index.html`, Markdown summary) | New |

Not a gate: the scanners' own gates stay where they are. DefectDojo is non-blocking and skipped
until its key exists.

## 1. Flow (push)

`ci/scripts/traceability/defectdojo-push.sh` runs at the end of the pipeline, next to the evidence
bundle, on `main`. It sends each report to DefectDojo's `reimport-scan` API with a built-in parser:

| Report | DefectDojo parser | Test title |
|---|---|---|
| `secret-scan/gitleaks-report.json` (redacted) | Gitleaks Scan | gitleaks (git history) |
| `iac-scan/iac-full.json` | Trivy Scan | Trivy IaC (config) |
| `vuln-scan/vuln-full.json` | Trivy Scan | Trivy dependencies (NuGet lock files) |
| `licence-scan/licence-full.json` | Trivy Scan | Trivy licences (NuGet) |
| `lint-scan/hadolint-full.json` | Hadolint Dockerfile check | hadolint (Dockerfiles) |
| `lint-scan/shellcheck-full.json` | ShellCheck Scan | ShellCheck (ci and infra scripts) |
| `image-scan/digest-<platform>.json` | Trivy Scan | Trivy image linux/amd64, linux/arm64 |
| `dast-reports/zap-baseline-report.xml` | ZAP Scan | ZAP baseline (SIL ingress) |

* Image scans: only the **pushed digest** per platform (what ships), not the local candidate scan.
* ShellCheck: our report is `json1`; the script sends its `comments` list, which is what the parser reads.
* ZAP: DefectDojo reads ZAP's XML report, so `verify-and-recover.sh` now also writes
  `zap-baseline-report.xml` next to the HTML and JSON ones (the only change to an existing step).
* Full reports are sent (every severity, accepted CVEs included), the same files as in the bundle.
  Accepting a finding is then done once, in DefectDojo, with a reason and an expiry.

**Layout in DefectDojo** (created on the first push, `auto_create_context`):

```
Product type MissionControl
└── Product mission-control
    ├── Engagement "CI GitLab main"        one per CI tool and branch
    │   ├── Test "Trivy image linux/amd64"  one per report; REIMPORTED every run
    │   └── ...
    ├── Engagement "CI GitHub main"
    └── ...
```

Reimport, not import: every run updates the same tests. A finding that is gone from the report is
closed (mitigated, with the date), a new one is added, a returning one is reactivated, an unchanged
one is left alone (`close_old_findings=true`). Each test records the release tag (`version`), run
number (`build_id`), commit and branch, so DefectDojo shows which run last saw a finding.
Findings are imported as not verified: a person verifies them.

Each run leaves `defectdojo/defectdojo-push.txt` (artifact `defectdojo-push` on GitHub and Azure):
per test, findings active now and what this push changed (new, closed, reactivated, unchanged),
the reports that were not present, and the link to the product's open findings.

| Tool | Where | Non-blocking by |
|---|---|---|
| GitLab | job `push_findings` (stage `audit_summary`) | `allow_failure: true`; rule needs `$DEFECTDOJO_API_KEY` |
| GitHub | step "Push Findings to DefectDojo" in `audit-summary` | `continue-on-error: true`; runs if the secret is set |
| Azure | step "Push Findings to DefectDojo" in `AuditSummary` | `continueOnError: true`; skips if the variable is unset |
| Jenkins | `post { always }`, after the evidence bundle | failure = unstable; skipped if the credential is missing |

## 2. Homelab setup

Own compose file, [`infra/defectdojo/compose.yml`](../infra/defectdojo/compose.yml), like Dependency-Track's:
own compose project and network, own PostgreSQL 18 and Valkey. Based on DefectDojo's own compose file
(tag 3.6.100), trimmed: no build sections, secrets required from `.env` instead of the published
defaults, images pinned by digest and pulled from Docker Hub (DefectDojo's default registry,
registry.defectdojo.com, logs each pull). Web UI and API on host port **8092**. Needs about 2 GB of RAM.

```bash
sudo mkdir -p /opt/defectdojo/db
cd /path/to/MissionControl/infra/defectdojo
cp .env.example .env && chmod 600 .env
${EDITOR:-nano} .env    # the three secrets from: openssl rand -hex 24 / -hex 32 / -hex 16
docker compose up -d
docker compose ps -a    # dd-initializer: Exited (0); the others Up. First start takes about a minute.
docker compose logs dd-initializer | grep 'Admin password'   # printed ONCE, on the first start
```

Log in at `http://defectdojo.homelab.local:8092` as `admin`, change the password (top right, profile),
then clear the terminal. Like Dependency-Track, every machine that talks to DefectDojo must resolve
`defectdojo.homelab.local` (browser PC hosts file, CI runner `/etc/hosts`). Check from the runner:
`curl -s -o /dev/null -w '%{http_code}\n' http://defectdojo.homelab.local:8092/login` (expect 200).

## 3. CI user and API key

```bash
infra/defectdojo/setup-ci.sh    # on the homelab host; prompts for the admin password
```

It creates (if missing) the product type and product, and a user `ci-pipeline` that is **not**
staff and **not** superuser, added to the authorized users of `mission-control` only. Open source
DefectDojo 3.x has no per-product roles (role-based access is DefectDojo Pro), so this is the
narrowest grant it offers: the user can import, reimport and create engagements and tests in that
product; it cannot delete, see other products or change settings (checked: section 6). The account
has a random password that is never stored; it logs in by key only. The script prints a new key once.

Store it as `DEFECTDOJO_API_KEY`: GitLab masked + protected variable, GitHub repository secret, Azure
secret pipeline variable, Jenkins "Secret text" credential with ID `defectdojo-api-key`.
`DEFECTDOJO_URL` is a plain variable in the pipeline files.

Rotation: run `setup-ci.sh` again. It replaces the key (the old one stops working at once); update
the four secrets. DefectDojo keys do not expire on their own.

## 4. Demo: "one place for every scanner"

1. Product `mission-control`, Findings, Open: findings of all scanners, filter by tool or severity.
2. Engagement "CI GitLab main", test "Trivy image linux/amd64": the import history (one row per run,
   with release tag and counts of new, closed, reactivated findings).
3. Fix or remove one finding, push again: it is closed with today's date; `defectdojo-push.txt` says `closed 1`.
4. Mark a finding false positive (or accept its risk, with an expiry) in DefectDojo: the next
   reimport keeps that status.

## 5. SonarQube and Dependency-Track

Planned next (second MCO-66 change):

* **Dependency-Track** pushes its findings into DefectDojo on its own schedule (Dependency-Track's
  DefectDojo integration, still in 5.x): a CVE published after a release reaches DefectDojo without a rebuild.
* **SonarQube**: DefectDojo's "SonarQube API Import" pull was **removed in DefectDojo 3.6**
  (with Tool Configurations and API Scan Configurations; DefectDojo Pro replaces it with paid
  Connectors). In open source the remaining way is a file: the pipeline reads issues and hotspots
  from the SonarQube API and pushes them with the "SonarQube Scan" parser.

## 6. What was tested, and what was not

Tested (2026-12-21, in a disposable container, not the homelab):
* `infra/defectdojo/compose.yml` starts on its own (3.6.100, PostgreSQL 18.6, Valkey 9.1.2); the UI answers on 8092.
* `setup-ci.sh`: product type, product, `ci-pipeline` user and key. The key could not list another
  product, could not push into it (403), and could not delete a test (403).
* `defectdojo-push.sh` against that server with real reports made locally: gitleaks (2 findings),
  Trivy IaC (3), Trivy NuGet dependencies (0), hadolint (4), ShellCheck (55), ZAP baseline XML (7,
  same as ZAP's own WARN count), Trivy image scan of a public image (643). 7 tests in "CI GitLab main",
  version, build id, commit and branch on each. Second push: all unchanged. A finding removed from
  the report was closed, and reactivated when it came back. A second CI tool got its own engagement.
  A wrong key: HTTP 403, exit 1. A finding marked false positive stayed so after the next reimport.
* `ci/tests/defectdojo-push-test.sh` (fake API, no network): parser and test mapping, run metadata,
  ShellCheck conversion, missing reports, a refused report, wrong key, unreachable server, bad input,
  key never printed.

Not tested yet:
* The pipeline steps themselves on any of the four tools (first run is on `main`), and the homelab stack.
* The licence report (no NuGet restore here) and the arm64 image report: same parser and code path as the tested ones.

## 7. Limits

* Not a gate, by design: the scanners gate; DefectDojo tracks.
* Not pushed yet: native C reports (cppcheck, clang-tidy and gcc write text; DefectDojo's Cppcheck
  parser needs SARIF), CodeQL (GitHub Security tab only), SonarQube and Dependency-Track (section 5).
* Open source DefectDojo: no per-product roles and no SSO. The CI key can also edit findings in
  its product (DefectDojo has no import-only grant in open source). Plain HTTP inside the homelab
  network, like Nexus and SonarQube.
* The same finding seen by two CI tools appears in both engagements: deduplication is off in a new
  DefectDojo (System Settings, "Deduplicate findings"). Turning it on should mark the second one
  duplicate; not tried yet.
