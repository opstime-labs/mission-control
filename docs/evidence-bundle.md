# Release evidence bundle (MCO-65)

Every main-branch run ends with **one zip that holds the audit evidence for that release**, stored in
Nexus next to the raw release it describes. An auditor gets one file, checks one signature, and has
the scan reports, test results, SBOMs, provenance and the run record together.

## What is in it

`mission-control-evidence-<release>.zip`, built by `ci/scripts/traceability/evidence-bundle.sh` in the
audit summary job, after `release-report.sh summary`:

| Path in the zip | Content | Comes from |
| :--- | :--- | :--- |
| `evidence/evidence.json` | CI tool, run ID and URL, branch, short **and full** commit SHA, Jira key, release tag, image ref and digest, raw release URL, outcome, result of every gate | `release-report.sh summary` |
| `evidence/summary.txt` | The audit comment posted to Jira | `release-report.sh summary` |
| `evidence/raw-release/` | The raw release's `.sha256` (+ `.sig`), CycloneDX SBOM, provenance (+ `.sig`) | Downloaded **from Nexus**: what was published, not a local copy |
| `evidence/reports/<name>/` | `secret-scan`, `iac-scan`, `vuln-scan`, `lint-scan`, `licence-scan`, `image-scan`, `native-scan`, `gitlab-sast` (GitLab only), `TestResults` (TRX), `sbom` (image SBOMs), `dast-reports` (ZAP, with `zap-coverage.txt`: the endpoints it reached) | The jobs' CI artifacts |
| `evidence/index.html` | One page per release: run, Jira key, full SHA, image, the pipeline gates coloured by result, every report folder linked (with its gate file) or listed as missing | Generated (`ci/scripts/lib/evidence_index.py`) |
| `evidence/MANIFEST.txt` | What is included, **what is missing and why**, signing status | Generated |
| `evidence/SHA256SUMS` | SHA-256 of every other file in the zip | Generated |

A report that a run did not produce (job switched off, skipped, or failed before it wrote one) is
listed under "Not present" in `MANIFEST.txt`. The bundle shows gaps; it never hides them.

The zip is reproducible: sorted entries, fixed timestamps and modes, so the same inputs give the same hash.

### The index page

Unzip the bundle and open `evidence/index.html` in a browser. It is a static page: everything taken
from the bundle is HTML-escaped, and a Content-Security-Policy meta tag allows no scripts and no
network requests, so a crafted file name inside a report cannot run code. "Present" means the job left
a report; pass or fail comes from the pipeline gate rows and each report's own gate file. The page
covers one release only: no history or trends (that would need a findings server such as DefectDojo).
Verify the bundle first: the page is listed in `SHA256SUMS` like every other file.

### Viewing it in GitLab and GitHub

The audit job also keeps two viewing copies in the `release-report` artifact. They are not signed:
the zip in Nexus is the record.

| Tool | What you see | Limit |
| :--- | :--- | :--- |
| GitLab | The job log prints `EVIDENCE_PAGE_URL=<job>/artifacts/file/release-report/evidence/index.html` (the bundle unzipped, with working links to every report) | Opens in the browser only if GitLab Pages is enabled on the instance (and Pages access control for a private project); otherwise it downloads. `artifacts:expose_as` is not used: it only shows on merge requests, and this job runs on main |
| Azure DevOps | `evidence-summary.md` on the run summary page (`##vso[task.uploadsummary]`, Extensions tab) | Markdown only: Azure artifacts download and never open in the browser |
| GitHub | `evidence-summary.md` on the run page ("Release Evidence summary"): run, gates, every report present or missing, the Nexus URL | Markdown only, no links into the bundle: GitHub artifacts download as a zip and never open in the browser |

Only the GitLab job sets `EVIDENCE_VIEW_COPY=true`, so only GitLab's artifact holds the unzipped
`evidence/` folder. On GitHub and Azure it would duplicate the zip, because their artifacts only download.

## Signing and storage

Next to the zip: `<zip>.sha256` (one line) and `<zip>.sha256.sig`. Vault signs the small checksum
manifest with the same `release-blob` transit key as the raw release (Vault rejects inputs over 1 MiB,
so it signs the manifest, not the zip). The job checks the signature against the pinned
`ci/keys/release-blob.pub` before it uploads anything.

| Tool | Signed | Where |
| :--- | :--- | :--- |
| GitLab | Yes, on `main` (`id_tokens` on `audit_summary`) | `raw-hosted/sensor-gateway/gitlab-<pipeline iid>/` |
| GitHub Actions | Yes, on push to `main` (`id-token: write` on `audit-summary`) | `raw-hosted/sensor-gateway/github-<run number>/` |
| Azure DevOps | Yes, on `main` (Azure OIDC) | `raw-hosted/sensor-gateway/azdo-<build id>/` |
| Jenkins | **No** (no Vault signer, same as its raw release); `MANIFEST.txt` says so | `raw-hosted/sensor-gateway/jenkins-<build number>/` |

The zip is also kept as part of the `release-report` CI artifact (90 days). On Azure DevOps a rerun adds
its own, for example `release-report-attempt-2.1`. In Nexus the bundle of a rerun has the same name, so
it replaces the first one: the CI artifact is then the only copy of the earlier result. If the bundle cannot be
built, signed or uploaded, the audit summary job fails (Jenkins: build marked unstable), because
evidence that was not stored is a failed audit record.

## Check a bundle (2 minutes)

```bash
B=https://nexus.homelab.local:8081/repository/raw-hosted/sensor-gateway/gitlab-123
Z=mission-control-evidence-123-abc1234.zip
for f in "$Z" "$Z.sha256" "$Z.sha256.sig"; do curl -sSf --cacert ci/keys/homelab-ca.crt -u "$NEXUS_USER" -O "$B/$f"; done
ci/scripts/verify/verify-evidence-bundle.sh "$Z" "$Z.sha256" "$Z.sha256.sig" ci/keys/release-blob.pub
# VERIFIED: mission-control-evidence-123-abc1234.zip sha256=... via signed manifest (key fingerprint ...)
# VERIFIED: mission-control-evidence-123-abc1234.zip: 23 files match SHA256SUMS
```

The verifier checks the signature, that the manifest names this zip, the zip's hash, every file
against `SHA256SUMS`, that no file is in the zip without being listed, and that no path escapes the
`evidence/` folder. `--unsigned <zip> <zip.sha256>` checks checksums only (Jenkins bundles:
integrity, not origin).

Local test, no Vault or Nexus needed (throwaway key, fake Nexus and Vault on localhost):
`ci/tests/evidence-bundle-test.sh`.

## Limits

* The bundle proves what the pipeline recorded and stored. It does not re-run any scan.
* `licence-scan` (MCO-63) and `image-scan` (MCO-64) are included whenever those jobs ran; a run where
  they were switched off or skipped shows them as "not present".
* The Jira audit comment is posted before the bundle exists, so it does not carry the bundle URL;
  the URL is in the job log and in `release-report/bundle.env`.
