# Secret scanning: findings, decision and prevention

Scope: full git history of `main` (222 commits at the time of the scan, 2026-12-17).
Tool: gitleaks v8.30.1, default ruleset, always run with `--redact`. No secret values appear in
this document, in the baseline file or in any CI report.

## 1. What was checked

| Check | Command (redacted) | Result |
|---|---|---|
| `.env` files ever tracked | `git log --all -- .env '*.env' '.env.*'` | Only `infra/control-plane/.env.example` (template, no values) |
| Current tree | `gitleaks dir --redact .` | No findings |
| Full history | `gitleaks git --redact .` | 17 findings, 1 rule, 1 file |

## 2. Findings

All 17 findings are rule `curl-auth-user` in `Jenkinsfile`, across 8 commits from 2026-10-07 to
2026-10-16.

| Commit | Findings | Value matched (variable names only) | State at the time |
|---|---|---|---|
| 345ff97, 3f925b9, b7c5599, 2598a04 | 2 each (8) | `\${NEXUS_USER}:\${NEXUS_PASS}` | live code |
| e9aaeb3, 5cc2503 | 2 each (4) | `\${JIRA_USER}:\${JIRA_TOKEN}` | live code |
| d5c0cdd | 1 | `\${JIRA_USER}:\${JIRA_TOKEN}` | live code |
| e33b95f | 4 | `\${JIRA_USER}:\${JIRA_TOKEN}` | commented-out code (`//`) |

**Commit e33b95f (4 findings, "2 lines printed").** Confirmed: the commit adds four separate
commented-out `curl -u` lines (Jenkinsfile lines 553, 594, 649 and 690 at that commit), two
in each of two duplicated blocks. All four lines have identical text, so any output that
de-duplicates lines (for example `sort -u`, or grepping the diff for unique matches) shows fewer
lines than findings. gitleaks counts each location separately, so 4 is correct.

## 3. Classification

**All 17 are false positives.** The `-u` argument in each case is an escaped Groovy/shell
variable reference, not a credential. Jenkins injected the real values at runtime from its
credentials store (`withCredentials`), so no user name, password or token was ever written to the
repository. The `ansible/group_vars/sil_nodes/vault.yml` file added in e33b95f stores values
as inline `!vault` ciphertext; it was not flagged and contains no plaintext.

Even so, the pattern was poor practice: `curl -u user:pass` puts the credential on the process
command line (visible in `ps`). It was already replaced by `curl -K <600-mode config file>`
(`ci/scripts/lib/jira-comment.sh`), and the current tree has no findings.

## 4. Decision

- **No rotation needed**: no secret value was committed.
- **No history rewrite**: rewriting shared history would break commit references used for
  traceability (Jira links, signed release digests) and would remove nothing sensitive.
- **Baseline**: the 17 findings are recorded in `ci/gitleaks-baseline.json` (redacted report;
  every `Secret` field is `REDACTED`). Scans ignore exactly these findings (same commit, file,
  line and column) and fail on anything new.
- The baseline only matches when the scan also runs with `--redact` (gitleaks compares the
  `Match`/`Secret` fields otherwise, and those are redacted in the file). `ci/scripts/scan/secret-scan.sh`
  always passes `--redact` for that reason.

## 5. Prevention

| Layer | Where | What it does | Blocking? |
|---|---|---|---|
| Pre-commit hook | `.githooks/pre-commit` | gitleaks on staged changes (`--pre-commit --staged --redact`); the same hook also runs ShellCheck and hadolint on staged files (MCO-68, see `docs/linting.md`) | Yes, locally. Activate per clone: `git config core.hooksPath .githooks` |
| CI history scan | `ci/scripts/scan/secret-scan.sh`, called by all four pipelines | gitleaks over the full history with the baseline; redacted JSON report as an artifact | Yes: build does not start on a new finding |
| GitLab Secret Detection | `.gitlab-ci.yml` job `secret_detection` (managed template) | GitLab's own analyzer (gitleaks-based, GitLab's ruleset), **current files only, not history** (job log: "using directory scan"), on a separate docker-executor runner (`infra/ansible/setup_gitlab_runner.yml`): not privileged, no Docker socket, only `registry.gitlab.com/security-products/*` images allowed | No (advisory). On by default (input `ENABLE_GITLAB_SECRET_DETECTION`); first green run: pipeline #87, 2026-12-17 (analyzer v7.44.1, no findings) |
| GitHub secret scanning + push protection | Repository setting on the GitHub repo (platform feature, not a workflow job) | GitHub scans pushed content and raises alerts; push protection rejects a `git push` containing a recognised token | Yes, at push time for supported token types. Free and on by default for public repos; confirmed enabled 2026-12-18 (`secret_scanning`, `secret_scanning_push_protection` in the repo API) |

Per pipeline:

- **GitLab**: job `secret_scan` in stage `audit` (`GIT_DEPTH: 0`); `build_and_test` needs it.
- **GitHub Actions**: job `secret-scan` (`fetch-depth: 0`); `build-and-test` requires it to succeed.
- **Azure DevOps**: job `SecretScan` in stage `AuditGate` (`fetchDepth: 0`); later stages depend on `AuditGate`.
- **Jenkins**: Stage 1, before the docs-only skip (a secret in a README is still a secret).

Platform-native controls: GitLab runs its analyzer as a pipeline job; GitHub's secret scanning and
push protection are repository features. Azure DevOps has a paid equivalent (GitHub Secret
Protection for Azure DevOps) for Azure Repos only; this project's code is hosted on GitHub, so it
does not apply. Jenkins has none, so it relies on the gitleaks gate.

Runner split: build, sign and deploy jobs need the host Docker daemon and the home network, so
they stay on the shell runner. The managed scanner only reads the checkout, so it runs on an
isolated docker-executor runner on the same host that cannot reach the Docker daemon. Its tags
(`docker`, untagged jobs off) are set in the GitLab UI when the runner is created.

The hook can be bypassed with `git commit --no-verify`; the CI scan is the backstop that cannot.
The scanner image is pinned by digest in `ci/tool-images.conf`, like every other CI tool.

Test: `ci/tests/secret-scan-test.sh` (throwaway clone, synthetic token) checks that the baselined
history passes, a missing baseline is refused, the hook blocks a staged token, the CI scan catches
a `--no-verify` commit, and the report is redacted.

## 6. If a real secret is ever found

1. Rotate it first (revoke at the source). Removing it from git does not un-leak it.
2. Record the finding and the rotation in the Jira issue.
3. Remove it from the current tree and load it from CI variables or Vault instead.
4. Only then decide on a history rewrite; never add a real secret to the baseline.
