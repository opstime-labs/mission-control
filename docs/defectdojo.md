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
| `vuln-scan/native-full.json` | Trivy Scan | Trivy dependencies (C libraries) |
| `licence-scan/licence-findings.json` (HIGH/CRITICAL, no `tests/`: `ci/trivy-licence.yaml`) | Trivy Scan | Trivy licences (NuGet) |
| `lint-scan/hadolint-full.json` | Hadolint Dockerfile check | hadolint (Dockerfiles) |
| `lint-scan/shellcheck-full.json` | ShellCheck Scan | ShellCheck (ci and infra scripts) |
| `image-scan/digest-<platform>.json` | Trivy Scan | Trivy image linux/amd64, linux/arm64 |
| `dast-reports/zap-baseline-report.xml` | ZAP Scan | ZAP baseline (SIL ingress) |
| `sonarqube/sonarqube-api.json` (from the SonarQube API, section 5.1) | SonarQube Scan | SonarQube (open issues + hotspots) |
| `native-scan/cppcheck.xml` (converted to SARIF) | Cppcheck Scan | cppcheck (src/native) |
| `native-scan/clang-tidy.txt` (converted to SARIF) | SARIF | clang-tidy (src/native) |
| `native-scan/gcc-analyzer.txt` (converted to SARIF) | SARIF | gcc -fanalyzer (src/native) |
| `codeql/<language>.sarif` (GitHub only, from `codeql.yml`) | CodeQL Scan | CodeQL cpp, CodeQL csharp |
| `gitlab-sast/gl-sast-report.json` (GitLab only) | GitLab SAST Report | GitLab SAST (Semgrep) |

* Image scans: only the **pushed digest** per platform (what ships), not the local candidate scan.
  The image reference is sent **without tag and digest** (`nexus.../sensor-gateway (ubuntu 24.04)`):
  DefectDojo hashes the Trivy target into each finding, so with the digest in it every new build
  closed and re-opened every CVE (seen on the homelab: 25 mitigated + 25 new per run; reproduced:
  630 closed + 630 new between two digests, 0 after the fix). The digest of each run is in the evidence bundle.
* ShellCheck: our report is `json1`; the script sends its `comments` list, which is what the parser reads.
* ZAP: DefectDojo reads ZAP's XML report, so `verify-and-recover.sh` now also writes
  `zap-baseline-report.xml` next to the HTML and JSON ones (the only change to an existing step).
  Since MCO-71 the scan is ZAP's API scan. The file and test names keep "baseline", so DefectDojo
  updates the same test and its history stays.
* C gate (cppcheck, clang-tidy, gcc -fanalyzer): DefectDojo's Cppcheck and SARIF parsers read
  SARIF only. cppcheck 2.13 (Ubuntu noble, the builder image) cannot write SARIF and clang-tidy never
  does, so `native-static-analysis.sh` also writes `cppcheck.xml` and
  [`diag-to-sarif.py`](../ci/scripts/traceability/diag-to-sarif.py) converts the three reports at push
  time. Finding lines only (notes and analyzer paths stay in the `.txt` report), repository paths, CWE
  as a rule tag, and the tool's own level: the gate's `-Werror` / `--warnings-as-errors` turns every
  warning into an error, which would make every finding High. Usually 0 findings, because the gate
  fails the build on any finding; the push still runs after a failed build (it runs `always`), so a
  finding that broke `main` shows up and closes once it is fixed.
* CodeQL runs on GitHub-hosted runners, which cannot reach the homelab. `codeql.yml` keeps each
  language's SARIF as an artifact and a job `push-to-defectdojo` on the self-hosted runner pushes it
  into "CI GitHub main" (build id `codeql-<run>`). Only for `main` (push, weekly schedule, manual), never
  for pull requests. The Security tab keeps its copy.
* Licences are the one filtered report (`docs/licence-scanning.md`, section 4.1). For the others, full
  reports are sent (every severity, accepted CVEs included), the same files as in the bundle.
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
then clear the terminal. Then turn on deduplication, so the same finding pushed by several CI tools is
counted once: Configuration, System Settings, tick **Deduplicate findings**, Submit. For findings already
imported: `docker exec dd-uwsgi python manage.py dedupe --dedupe_sync`. Like Dependency-Track, every machine that talks to DefectDojo must resolve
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

## 5. SonarQube and Dependency-Track (pull)

Two tools keep their own findings and are read, not re-scanned.

| Source | Who moves the findings | When | DefectDojo test |
|---|---|---|---|
| SonarQube | the pipeline: `sonar-export.sh` reads the SonarQube API, `defectdojo-push.sh` pushes the file | every `main` run, in the push step | "SonarQube (open issues + hotspots)" in "CI <tool> main" |
| Dependency-Track | Dependency-Track itself (its DefectDojo integration) | on its own schedule, default 15 minutes past each hour | "Dependency-Track <project> <version>" in "Dependency-Track (continuous)" |

### 5.1 SonarQube: why the pipeline pulls

DefectDojo's own SonarQube pull ("SonarQube API Import", with Tool Configurations and API Scan
Configurations) was **removed in DefectDojo 3.6.0** (deprecated in 3.2; DefectDojo Pro replaces it
with paid Connectors; open source: "import the tool's report as a file"). So the pull moved into the
pipeline: [`sonar-export.sh`](../ci/scripts/traceability/sonar-export.sh) reads
`/api/issues/search` (open issues: bugs, vulnerabilities, code smells) and `/api/hotspots/search`
(hotspots to review) and writes `sonarqube/sonarqube-api.json`, which the "SonarQube Scan" parser
reads. Open items only: something resolved or reviewed **in SonarQube** drops out and DefectDojo
closes it on the next push, so SonarQube stays the place to triage Sonar's own findings.

The export fixes up one thing for the parser: SonarQube's `messageFormattings` on a hotspot is a
list of objects, and DefectDojo 3.6.100 answers HTTP 500 on it (checked), so it is dropped.

**Read token.** The analysis token (`SONAR_TOKEN`) cannot do this: it only runs analysis (checked:
403 on the hotspots API). Make a user that can only browse the project, and a token for it:

1. SonarQube, Administration, Security, Users: create `defectdojo-reader` (local user, random password you do not keep).
2. Project `mission-control-api`, Project Settings, Permissions: give `defectdojo-reader` **Browse** only.
3. Administration, Security, Users, `defectdojo-reader`, Tokens: generate a user token (set an expiry).
4. Store it as `SONAR_READ_TOKEN`: GitLab masked variable, GitHub secret, Azure secret variable,
   Jenkins "Secret text" credential `sonar-read-token`. Without it the export is skipped and the
   other reports are still pushed.

### 5.2 Dependency-Track: it pushes on its own schedule

Dependency-Track 5.x still has its DefectDojo integration: it sends each linked project's findings
(Finding Packaging Format) to a DefectDojo engagement, and reimports on every cycle. This is what
makes it useful: a CVE published after a release reaches DefectDojo without a rebuild.

* One test per release and platform, titled "Dependency-Track <project> <version>", so releases do not
  overwrite each other.
* The link is two project properties per version (`defectdojo.engagementId`, `defectdojo.testTitle`).
  Every release creates new project versions, so `dtrack-upload.sh` sets them itself when the plain
  CI variable `DTRACK_DEFECTDOJO_ENGAGEMENT_ID` is set. That needs `PORTFOLIO_MANAGEMENT_CREATE`
  on the CI service account (a wider grant than upload only: it can add data to any project).
* The Dependency-Track container reaches DefectDojo as `defectdojo.homelab.local` through
  `extra_hosts: host-gateway` in [`infra/dependency-track/compose.yml`](../infra/dependency-track/compose.yml)
  (containers do not read the host's `/etc/hosts`). Schedule: `DTRACK_DEFECTDOJO_CRON` in its `.env`
  (cron, default `15 * * * *`; upstream default is daily at 02:00).

Setup, once both stacks run (restart Dependency-Track first to pick up the compose change:
`cd infra/dependency-track && docker compose up -d`):

```bash
infra/dependency-track/link-defectdojo.sh   # prompts for both admin passwords
```

It creates the engagement "Dependency-Track (continuous)" and a DefectDojo user `dependency-track`
(authorized on `mission-control` only) with its own key; stores that key as the encrypted secret
`DEFECTDOJO_API_KEY` **inside Dependency-Track** (it never goes to CI); turns the integration on
(URL, key secret, reimport); grants the CI service account `PORTFOLIO_MANAGEMENT_CREATE`; links every
existing `mission-control` project version; and prints the engagement id. Set that id as the plain
variable `DTRACK_DEFECTDOJO_ENGAGEMENT_ID` (GitLab variable, GitHub repository variable, Azure
variable). Rotation: run the script again.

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

Tested (2026-12-21, second change, same disposable setup):
* `sonar-export.sh` against SonarQube 26.12 (the pinned image) after a scanner run: open issues
  exported and pushed; the analysis token was refused (403) on hotspots. On 26.12 the security-hotspot
  rules of that scan came back as issues of type VULNERABILITY and the hotspots API returned none,
  so the hotspot path was checked with a hand-made hotspot pushed to DefectDojo (accepted) and in the
  offline test. `ci/tests/sonar-export-test.sh` (fake API): file shape, normalisation, paging, 401, bad input.
* Dependency-Track 5.2.3 from `infra/dependency-track/compose.yml` with the cron set to every minute:
  `link-defectdojo.sh` ran clean; a version uploaded before the link was linked by the script, one
  uploaded after by `dtrack-upload.sh`; Dependency-Track created one DefectDojo test per version and
  reimported them on the next cycles (no duplicates). `dtrack-upload-test.sh` covers the link (409, 403, no id).
* **Not with findings**: the sandbox had no vulnerability data (NVD unreachable), so those tests had 0
  findings. The Finding Packaging Format parser is DefectDojo's own; findings flowing through it are
  not yet seen here.
* C gate and CodeQL, against the same disposable 3.6.100: a planted heap overflow and leak in
  `sensor_hal.c` (cppcheck 2.13, clang-tidy 18, gcc 13.3) gave 3 + 2 + 3 findings with file, line and
  CWE (e.g. cppcheck CWE-788/401, gcc CWE-122/401); a second push left them unchanged, the clean code
  closed them all, the bug again reactivated them. Real CodeQL 2.27.7 SARIF (`cpp/very-likely-overrunning-write`
  on the same bug) was accepted and unchanged on reimport. `defectdojo-push-test.sh` covers the conversion.

* GitLab SAST (MCO-77, 2026-12-23), against a disposable 3.6.100: a real `gl-sast-report.json` gave 3 findings with
  file, line and CWE. A second push left them unchanged, an empty report closed them, the first report reactivated
  them, and a finding marked false positive stayed that way.

Seen on the homelab since then (2026-12-21 to 2026-12-22): GitHub run #214 pushed 13 reports, GitLab #127
ran `push_findings` green, CodeQL results arrived from the GitHub workflow, and Jira issues were created.

A Jira issue closing after a real fix was seen on 2026-12-22: the ShellCheck notes were grouped and verified, which
filed SEC-5 and SEC-6. After the fix was merged,
[GitHub run #223](https://github.com/opstime-labs/mission-control/actions/runs/51099719529) closed all 68
findings, and both issues moved to Done without anyone touching them in Jira.

Not seen yet: the Jenkins push.

## 7. Limits

* The [security metrics dashboard](security-metrics.md) reads DefectDojo's tables. After an upgrade of DefectDojo,
  run its check (section 5 there).
* Not a gate, by design: the scanners gate; DefectDojo tracks.
* Dependency-Track: one test per release and platform, and every linked version keeps reporting
  (Dependency-Track 5.2.3 re-sends all linked projects each cycle, inactive ones too). A CVE fixed in
  the latest release therefore stays active in that engagement through the older versions. The
  "Trivy image" tests in the CI engagements show the current image. Unlinking old versions was left
  out on purpose: it needs PORTFOLIO_MANAGEMENT_DELETE, which also lets a key delete projects.
* CodeQL is in the GitHub engagement only (the other CI tools do not run it). The C reports go
  through our own converter (`diag-to-sarif.py`), not a DefectDojo parser of their text.
* SonarQube: open issues and hotspots only, at most 10,000 of each (SonarQube's search limit), main
  branch only (Community Build). Jenkins has no Dependency-Track step, so nothing to link there.
* Open source DefectDojo: no per-product roles and no SSO. The CI key can also edit findings in
  its product (DefectDojo has no import-only grant in open source). Plain HTTP inside the homelab
  network, like Nexus and SonarQube.
* Every CI tool pushes the same reports into its own engagement, so without deduplication each finding
  is counted once per tool (seen on the homelab: 3 tools x 191 = about 580 open). Deduplication is off
  in a new DefectDojo: turn it on (section 2, last step). Checked: after `manage.py dedupe` the second
  tool's copies were marked duplicate and inactive, pointing at the first, and stayed so on the next push.

## 8. Jira (one way: DefectDojo files and closes issues)

Phase 1 sends findings from DefectDojo to Jira and never the other way. Nothing in Jira calls DefectDojo,
so DefectDojo stays inside the homelab network. DefectDojo needs outbound HTTPS to the Jira Cloud site.

| Event in DefectDojo | In Jira (project `SEC` by default) |
|---|---|
| A finding is **active and verified** | An issue is created ("push all issues"). Priority follows severity (Critical Highest ... Info Lowest), labels `defectdojo`, `mission-control` and the CVE/CWE id, with a link back to the finding |
| A later scan no longer finds it (reimport closes it) | The issue moves to the workflow's done status |
| A later scan finds it again | The issue is reopened, not duplicated |
| A note is added | A comment |

CI imports every finding **unverified**, and so does Dependency-Track: its own default is verified,
so CI and `link-defectdojo.sh` set the project property `defectdojo.verified=false` on each linked
version (seen on the homelab: before that, three Dependency-Track OpenSSL CVEs were filed in Jira
without triage). Nothing reaches Jira by itself: verifying a finding in triage is what files it.
Versions linked before this change: run `infra/dependency-track/link-defectdojo.sh` once more. Findings
already imported as verified stay verified (a reimport does not reset it). Duplicates (deduplication, section 2) and inactive findings are never filed.
A finding that comes back after being fixed is reopened in Jira, but DefectDojo marks it unverified
again (re-triage it).

Setup, once:
1. Create the Jira project (key `SEC`, or set `JIRA_PROJECT_KEY`) and **one issue in it**, any summary:
   the script reads the workflow's close and reopen transitions from it (delete it afterwards).
2. Make an API token for the Jira account DefectDojo will use (id.atlassian.com > Security > API tokens).
   Prefer an account that can reach only that project: DefectDojo stores the token **in plain text in
   its database**, so its backups are as sensitive as the token.
3. Run `infra/defectdojo/setup-jira.sh` (prompts for the Jira account, the token and the DefectDojo
   admin password; prints neither). It checks the account, project, issue type and workflow first,
   then turns Jira on (web hook off), adds the Jira instance and links the `mission-control` product.
   Run it again to change a setting or rotate the token. Optional `JIRA_MINIMUM_SEVERITY` (e.g. `Medium`)
   keeps lower findings out of Jira even when verified.
4. Findings verified before this: open each and push once (the Jira arrow); new verifications push by themselves.

Tested against the disposable DefectDojo 3.6.100 with a fake Jira Cloud API (not a real Jira): the
script refused a wrong token and an empty project, set everything on the second run without
duplicates; verifying two findings created two issues with the mapped priority and CWE label;
unverified ones were not filed; a reimport that closed them sent the close transition, one that found
them again sent the reopen transition, and no second issue was created. Not tested: a real Jira Cloud
site (field and workflow differences). Filing and closing have since worked on the homelab's real Jira Cloud
project (section 6); reopening an issue there has not been seen yet.

**Many small findings, one Jira issue.** Verifying 50 lint findings one by one files 50 issues. Group them
first: open the **test** (the product's findings list has no "create group"), select the findings, Bulk Edit, tick
Status with Active + Verified, and Group with Create + a name, then submit. DefectDojo files one issue for
the group and closes it when every finding in the group is closed (seen on the homelab, section 6).
Do not remove verified findings from a group: each one then gets its own issue.

Groups need a **Jira minimum severity** in System Settings. With it empty, DefectDojo 3.6.100 creates the
group and then answers HTTP 500 at the Jira push (seen on the homelab, 2026-12-22), and a reimport that
closes findings of a group takes the same path. `setup-jira.sh` used to empty it; it now sets `Info` (files everything).

Phase 2 (both ways) would add a Jira web hook to `https://<defectdojo>/jira/webhook/<secret>`, which
needs DefectDojo reachable from Jira Cloud over public HTTPS (for example a tunnel exposing only that
path). The script already maps the resolutions "Won't Do" (risk accepted) and "False Positive" for it.
