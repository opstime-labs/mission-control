# Security metrics dashboard (MCO-75)

One Grafana page on the homelab that answers five questions: did the pipelines pass, do all scanners report, what is open, how fast is it fixed, and what did the gates do.

```mermaid
flowchart LR
    DD[("DefectDojo PostgreSQL<br/>findings, tests, imports")] -- "named columns only" --> G["Grafana :8093"]
    N["Nexus<br/>evidence bundles"] --> C["Collector<br/>every 15 minutes"]
    L["GitLab API<br/>jobs of main"] --> C
    H["GitHub API<br/>runs of main"] --> C
    C --> M[("schema metrics<br/>same PostgreSQL")] --> G
```

The same Grafana also has a page for [container health](container-health.md).

Everything is in [`infra/metrics/`](../infra/metrics/): the compose file, the collector, the database setup, and the data source and dashboard as files, so Grafana can be rebuilt without clicking. Nothing in the pipelines changes, and nothing here can stop a release.

## 1. What each number means

| Panel | Source | How it is calculated |
|---|---|---|
| Latest run per CI tool | GitLab's and GitHub's public APIs; for Azure DevOps and Jenkins the last evidence bundle | Status, time and link of the newest run of `main`. Reading Azure DevOps or Jenkins directly needs a login, which this dashboard does not have. A bundle is written at the end of a run, so a run in progress, or one that stopped before the bundle, is not seen. A rejected release review shows as "review rejected" for GitHub, which itself calls that run failed, and as "not deployed" for Azure DevOps (as failed before MCO-76) |
| Designed coverage | [`coverage.json`](../infra/metrics/config/coverage.json) | Written by hand from [pipelines](pipelines.md). A statement, not a measurement |
| Measured coverage | DefectDojo import history | The last import of each expected scanner report, per CI tool. The percentage counts reports from the last 8 days, because Azure DevOps and Jenkins run weekly |
| Open findings | DefectDojo | Active findings of `main`. Not duplicates, accepted risks or false positives |
| Dependency-Track | DefectDojo | On its own: every old release keeps reporting its CVEs, so one CVE counts once per release and platform |
| Time to fix | DefectDojo | From first seen to closed. Mean, median and the number of fixes behind them. A finding that came back counts only once it is closed again, from the first time it was seen |
| Closures not counted | [`mttr-exclusions.json`](../infra/metrics/config/mttr-exclusions.json) | See section 2 |
| Gate results, releases | `evidence.json` in each release's [evidence bundle](evidence-bundle.md) | Signed: the sign-and-promote gate passed. Jenkins releases are unsigned and shown apart |
| Duration, failed jobs | GitLab's public API | Running time without the wait for approval, which is how GitLab counts it. Failed jobs include the ones that passed on a retry |

## 2. Closed does not always mean fixed

DefectDojo closes a finding when a scanner stops reporting it. Twice that had nothing to do with a fix:

* The image digest was part of a Trivy finding's identity, so every build closed all image CVEs and created them again (fixed in PR 115).
* A filter stopped sending LOW and test-only licence findings, and 78 closed in one run (PR 126).

Counted as fixes, both would make the time to fix look much better than it is. `mttr-exclusions.json` names each case by test title, time window and, where needed, CI tool, with a reason, and the dashboard shows how many were left out. **A change that makes a scanner report less needs an entry here.**

The windows come from the run times. Azure has its own entry for the first cause, because its first run after PR 115 started later (14:40 UTC on 2026-12-21) than those of GitHub and GitLab.

## 3. Setup

On the homelab host, with DefectDojo running:

1. **Nexus account.** In Nexus, create a role with only `nx-repository-view-raw-raw-hosted-browse` and `nx-repository-view-raw-raw-hosted-read`, and a local user `metrics-reader` with that role.
2. **Database.** This creates two logins and the schema, and writes `.env` (mode 600) with generated passwords:

   ```bash
   infra/metrics/setup-db.sh
   ```

3. **Settings.** Put `NEXUS_USER` and `NEXUS_PASSWORD` in `infra/metrics/.env`. Add `grafana.homelab.local` to the hosts file of the PC you browse from.
4. **Start and check.**

   ```bash
   cd infra/metrics && docker compose up -d --build
   docker compose logs -f metrics-collector    # config, nexus and gitlab: "ok"
   ./check.sh                                  # ends with CHECK PASSED
   ```

5. Open `http://grafana.homelab.local:8093` as `admin`. The password is `GRAFANA_ADMIN_PASSWORD` in `.env`.
6. Compare the counts that `check.sh` prints with DefectDojo's own open findings page (filter: active, not duplicate) before you quote a number.

GitLab.com and GitHub each allow 60 requests an hour without a login. GitHub needs 4, or 8 while its newest run is a failed one. On GitLab, the history needs one request per pipeline, so the first two or three hours show "rate limited, N pipelines left". It continues on its own, newest first.

## 4. Who can read what

`SELECT` on all of DefectDojo's tables would be read-only and still hand over every secret in them: API keys in clear text, password hashes, sessions and the Jira token (checked on 3.6.100).

| Login | DefectDojo's tables | Schema `metrics` |
|---|---|---|
| `grafana_reader` | Named columns of five tables ([`grants.sql`](../infra/metrics/db/grants.sql)). No finding descriptions | Read |
| `metrics_writer` (collector) | Nothing | Read and write |

* Each run of `setup-db.sh` removes every earlier grant first, so a grant that was added by hand does not survive. `check.sh` fails if a secret becomes readable.
* The collector sends the Nexus password to Nexus only: it follows no redirects.
* No database port is published. Both containers join DefectDojo's compose network.
* New passwords: `setup-db.sh --rotate`, then `docker compose up -d`.

## 5. After a DefectDojo upgrade

The queries read DefectDojo's internal tables, which can change in any release. After every upgrade:

```bash
infra/metrics/setup-db.sh && infra/metrics/check.sh
```

A renamed column stops `setup-db.sh` with the name of the column; a changed meaning does not, so compare the counts again. The dashboard uses functions, not views, because PostgreSQL refuses to change a column that a view uses, which could stop DefectDojo's own upgrade.

`docker compose down` in `infra/defectdojo` cannot remove its network while these containers use it. Stop them first.

## 6. Limits

* As of the last scan or the last collection (every 15 minutes), not real time.
* Findings history starts on 2026-12-20, when DefectDojo went live. A mean over a few days and a few findings says little: read it with the number of fixes.
* `main` only. Most blocked changes stop on GitHub pull requests, and those are not collected.
* A failed GitLab job is a gate that blocked or a job that broke. The page links to the job and does not guess.
* "Signature stored" means a signature file is next to the bundle. The collector does not verify it; [`verify-evidence-bundle.sh`](../ci/scripts/verify/verify-evidence-bundle.sh) does.
* A finding accepted today is left out of the whole open-over-time line, because the date it was accepted is not read.
* Not a compliance report, and no alerts.
* Azure DevOps runs before MCO-76 record a rejected release review as failed in gates 6 and 7 (verified, deployed), although no signature check failed. Their evidence is signed, so it stays as it is. Later runs record both as not run.
* Finding titles are only in the last row, which is closed by default. Keep it closed in public screenshots.

## 7. What was tested, and what was not

Tested on 2026-12-23, in throwaway containers, not on the homelab:

* `ci/tests/metrics-dashboard-test.sh`: the grants, the collector against a fake Nexus, GitLab and GitHub (paging, retried jobs, rate limit, wrong password, broken bundle), the calculations with known answers, and every dashboard query as `grafana_reader`. No pipeline runs it.
* DefectDojo 3.6.100 with made-up reports sent by the real `defectdojo-push.sh`: setup, `check.sh`, and Grafana 13.4.1 drawing every panel without a query error.
* Nexus 3.70.1 and 3.76.1 with a browse-and-read account: listing and reading bundles. Community Edition 3.99.2 refuses a search that starts with a wildcard, which failed on the homelab, so the collector lists the repository instead.
* GitLab's real API: all 109 pipelines of `main` that ran, over several runs because of the rate limit. The computed duration of #140 (419 s) and #127 (394 s) equals GitLab's.

On the homelab, 2026-12-23: `check.sh` passed; 43 evidence bundles (Nexus Community Edition) and 111 GitLab pipelines were collected.

Not tested yet: a Dependency-Track finding, and an upgrade of DefectDojo.
