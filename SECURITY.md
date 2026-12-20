# Security policy

MissionControl is a personal portfolio project: a .NET 10 API with a native C sensor library,
built and released by four CI tools into a homelab. It is not a product and has no users to
patch, but security reports are welcome and taken seriously.

## Reporting a vulnerability

Please **do not open a public issue**. Use GitHub's private vulnerability reporting:
**Security → Advisories → Report a vulnerability** on this repository. Only the maintainer sees it.

Include what you found, where (file, commit or pipeline), and how to reproduce it. You should get
a first answer within 7 days. If the report is valid, the fix lands on `main` with a Jira key
(`MCO-<n>`), and you are credited in the advisory unless you ask not to be.

**Accidentally committed secrets:** report them the same way. Push protection and the gitleaks
gate (`ci/scripts/scan/secret-scan.sh`) should stop them, but a leaked credential is rotated first,
then removed.

## Supported versions

Only `main`. Releases are rebuilt from `main`; there are no maintained older branches.

## In scope

- Source in this repository (`src/`, `ci/`, `infra/`, `ansible/`, pipeline definitions).
- The supply chain this repo defines: signing and verification of images, SBOMs, raw releases
  and provenance (see [`docs/signing.md`](docs/signing.md), [`docs/sbom.md`](docs/sbom.md)).

## Out of scope

- The homelab hosts themselves (Nexus, Vault, runners, SIL target). They are not reachable from
  the internet.
- Findings in `tests/c-seeded/`: those 12 bugs are **deliberate**, a benchmark for the C static
  analysis tools ([`docs/c-static-analysis.md`](docs/c-static-analysis.md)).
- Accepted findings with a written reason and an expiry date (`.trivyignore.yaml`,
  `infra/builder/.trivyignore.yaml`, `infra/builder/trivy-ignore.rego`), until they expire.
