# Dependency-Track: SBOM monitoring after release (MCO-61)

Trivy gates a release at build time: it checks the image against the advisories known **that day**.
Dependency-Track covers the time after that. Every signed SBOM is stored per release, and
Dependency-Track re-checks the stored SBOMs whenever its vulnerability data updates. A CVE published
next month shows up on the release that contains the component, without rebuilding or rescanning it.

| | Trivy (`scan-image-digest.sh`) | Dependency-Track |
|---|---|---|
| When | Once, in the pipeline | Continuously, after release |
| Input | The pushed image digest | The attested CycloneDX SBOM of that digest |
| Role | **Gate**: HIGH/CRITICAL fails the build | **Monitor**: never fails the build |
| Answers | "Is this image OK to ship today?" | "Which shipped releases contain the vulnerable component?" |

## 1. Flow

1. `sign_image` writes `sbom/sbom-linux-<arch>.cdx.json` and attests them onto the image digest (`docs/sbom.md`).
2. `ci/scripts/sbom/dtrack-upload.sh` sends the **same files** to Dependency-Track:
   one project per platform (`sensor-gateway-linux-amd64`, `sensor-gateway-linux-arm64`),
   version = release tag, tag `mission-control`, newest version marked "latest".
3. The script waits until Dependency-Track reports the BOM as processed, then logs the findings
   count and a link to the project. It fails on a rejected upload, a `FAILED` processing status,
   a timeout, or a wrong/expired key. It never fails on findings.
4. If the SBOM lists a third-party C library, the script also sends a VEX: why each accepted CVE of that
   library does not affect us (section 4).
5. The pipeline step is non-blocking and is skipped until the API key secret exists.

| Tool | Where | Non-blocking by |
|---|---|---|
| GitLab | job `track_sbom` (stage `release_gate`, after `sign_image`) | `allow_failure: true`; rule needs `$DTRACK_API_KEY` |
| GitHub | step "Send SBOMs to Dependency-Track" in `container-security-and-publish` | `continue-on-error: true`; runs if the secret is set |
| Azure | step "Send SBOMs to Dependency-Track" after "Publish SBOM" | `continueOnError: true`; skips if the variable is unset. A failed upload marks stage 4 orange, and the release review still starts (MCO-79) |
| Jenkins | none | Jenkins produces no SBOM yet (`docs/sbom.md`, section 3) |

## 2. Homelab setup

Its own compose file, [`infra/dependency-track/compose.yml`](../infra/dependency-track/compose.yml), like
Vault's: own compose project, own network, own PostgreSQL 17. It does not touch Nexus, Jenkins or
SonarQube, however those are started. Services: `dtrack-db` (no published port), `dtrack-apiserver`
(API on host port **8091**), `dtrack-frontend` (web UI on **8090**). Dependency-Track v5 needs only
PostgreSQL: no message broker. All three images are pinned by digest.

```bash
sudo mkdir -p /opt/dtrack/db /opt/dtrack/data
sudo chown 1000:1000 /opt/dtrack/data && sudo chmod 770 /opt/dtrack/data   # API server runs as UID 1000
cd /path/to/MissionControl/infra/dependency-track
cp .env.example .env && chmod 600 .env
${EDITOR:-nano} .env   # DTRACK_DB_PASSWORD from: openssl rand -base64 24; check DTRACK_API_BASE_URL
docker compose up -d
docker compose ps      # dtrack-apiserver should become (healthy) in about a minute
```

`DTRACK_API_BASE_URL` is the API address **as your browser reaches it** (the UI calls the API from
the browser). Host name `dtrack.homelab.local` (the mini PC's IP). Every machine that talks to
Dependency-Track must resolve it: your browser's PC (on Windows: `C:\Windows\System32\drivers\etc\hosts`,
edited as administrator, then `ipconfig /flushdns`) and the CI runner host (`/etc/hosts`), because the
pipelines upload to `DTRACK_URL=http://dtrack.homelab.local:8091`. Check from Windows with
`Test-NetConnection dtrack.homelab.local -Port 8091`, from the runner with `curl -s http://dtrack.homelab.local:8091/api/version`.
The API server needs about 2-3 GB of RAM (`mem_limit: 3g`).

First login at `http://dtrack.homelab.local:8090`: `admin` / `admin`, then Dependency-Track forces a
password change.

**Vulnerability data.** The NVD mirror starts on its own at boot and needs outbound HTTPS. NVD
matches by CPE, which is weak for Ubuntu and NuGet packages. Also enable OSV (ecosystems Ubuntu
and NuGet) and GitHub Advisories in the administration settings for package-URL matching.

## 3. CI service account and API key

A service account (v5.2+) is a machine identity: no password, only API keys, which **expire**
(default 30 days, maximum 366). Permissions: `BOM_UPLOAD`, `PROJECT_CREATION_UPLOAD` (create a
project on the first upload of a new platform), `VIEW_PORTFOLIO` (read back the metrics for the log) and
`VULNERABILITY_ANALYSIS_UPDATE` (send the VEX, section 4).

Tested against 5.2.3 (run on the homelab host; the admin password is prompted, the key is printed once):

```bash
API=http://localhost:8091
read -rsp 'Dependency-Track admin password: ' PW; echo
JWT="$(curl -sf -X POST "$API/api/v1/user/login" --data-urlencode username=admin --data-urlencode "password=$PW")"; unset PW
curl -sf -X POST "$API/api/v2/service-accounts" -H "Authorization: Bearer $JWT" \
  -H 'Content-Type: application/json' -d '{"name":"ci-pipeline"}'           # becomes svc:ci-pipeline
for p in BOM_UPLOAD PROJECT_CREATION_UPLOAD VIEW_PORTFOLIO VULNERABILITY_ANALYSIS_UPDATE; do
  curl -sf -o /dev/null -X POST "$API/api/v1/permission/$p/user/svc:ci-pipeline" -H "Authorization: Bearer $JWT"
done
curl -sf -X POST "$API/api/v2/service-accounts/ci-pipeline/api-keys" -H "Authorization: Bearer $JWT" \
  -H 'Content-Type: application/json' -d '{"comment":"CI uploads","expires_in_days":90}'
# -> {"public_id":"...","key":"odt_...","expires_at":...}: store "key" as a masked CI secret, then clear the terminal
```

Store the key as `DTRACK_API_KEY`: GitLab masked + protected variable, GitHub repository secret,
Azure secret pipeline variable. `DTRACK_URL` and `DTRACK_UI_URL` are plain variables in the
pipeline files. Rotation: create a new key, update the three secrets, delete the old key
(`DELETE /api/v2/service-accounts/ci-pipeline/api-keys/<public_id>`). An expired key makes the
step fail with HTTP 401 and a hint; the release itself still goes through.

## 4. VEX: accepted CVEs that do not affect us (MCO-85)

Dependency-Track finds cJSON's CVEs by CPE. We have already reviewed them (`docs/native-dependencies.md`,
section 3), but it cannot know that, so it reported them again for every release. A VEX (Vulnerability
Exploitability eXchange) file tells it: "not affected, because ...".

* **One source.** `ci/scripts/lib/make_vex.py` makes the VEX from `.trivyignore.yaml`, the list the Trivy gate
  uses. Each entry for a C library also has a `vex:` key, the CycloneDX justification (`code_not_present`,
  `requires_environment`, ...). `vuln-scan.sh` fails in the audit stage if it is missing or wrong.
* **Result.** The finding stays in Dependency-Track as `NOT_AFFECTED` with our reason, and is suppressed: it no
  longer counts, and it is not sent to DefectDojo.
* **Only C libraries.** An accepted CVE in the base image or a NuGet package gets no VEX. There, "accepted" can
  mean "affected, and we live with it".
* **Expiry.** An expired entry is left out, so the next release shows the finding again. Earlier releases keep
  the analysis they got.

A service account made before MCO-85 needs one more permission. On the homelab host:

```bash
API=http://localhost:8091
read -rsp 'Dependency-Track admin password: ' PW; echo
JWT="$(curl -sf -X POST "$API/api/v1/user/login" --data-urlencode username=admin --data-urlencode "password=$PW")"; unset PW
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API/api/v1/permission/VULNERABILITY_ANALYSIS_UPDATE/user/svc:ci-pipeline" -H "Authorization: Bearer $JWT"
unset JWT   # expected: 200, or 304 if it was already there
```

Without it the SBOM is still uploaded, but the step ends with "VEX refused (403)".

## 5. Demo: "a new CVE matches an old release"

1. Projects, filter by tag `mission-control`: one project per platform, one version per release.
2. Open an older version: Components (from the attested SBOM, including `sensor_hal` with its
   SHA-256) and Audit Vulnerabilities (findings added after that release shipped).
3. Component search (for example `openssl`) lists every release that contains it.

## 6. What was tested, and what was not

Tested (2026-12-20, in a disposable container, not the homelab):
* `infra/dependency-track/compose.yml` starts on its own and the API server becomes healthy (5.2.3, PostgreSQL 17.12).
* Service account + key created with the commands in section 3.
* `dtrack-upload.sh` against that server: two SBOMs made by the pinned Trivy (13 and 102
  components), projects auto-created with tag and version, a second version took over "latest",
  a wrong key was refused with HTTP 401 and exit 1.
* `ci/tests/dtrack-upload-test.sh` (fake API, no network): v5 and v4 response shapes, `FAILED`
  processing, timeout, 401, unreachable server, non-CycloneDX input, unsafe key or project name,
  key never printed.

VEX (2026-12-24, disposable 5.2.3 with four cJSON CVEs entered by hand, because the NVD was not reachable):
* All four findings became `NOT_AFFECTED`, suppressed, with our reasons. The CI key had only the permissions above.
* A VEX that names cJSON only by reference is accepted with HTTP 200 and changes nothing. The component must be
  in the file, so `make_vex.py` copies it from the SBOM.
* What goes to DefectDojo (a stand-in server): no cJSON CVE with the VEX, all four without it.

On the homelab (2026-12-24): Dependency-Track matched cJSON 1.7.19 by CPE and reported 4 of the 6 CVEs that
Trivy finds (not CVE-2026-29036 and CVE-2026-87933).

On the homelab (2026-12-20): the stack runs on the mini PC from `infra/dependency-track/compose.yml`
and the web UI login works from a Windows PC via `dtrack.homelab.local`.

Not tested yet:
* The VEX step in a pipeline, against the homelab server.

## 7. Limits

* Not a gate, by design. A policy gate on Dependency-Track findings would duplicate Trivy and
  depend on a homelab service being up at release time.
* The VEX applies to findings that exist when it arrives. An accepted CVE that Dependency-Track matches later
  shows up as open on that release until the next one.
* The VEX goes to Dependency-Track only. It is not signed or attached to the image.
* The raw tarball SBOM (`mission-control-api-<tag>.tar.gz.cdx.json`) is not uploaded yet: only the
  two image SBOMs.
* No notifications yet (email, Jira or webhook on a new finding), and Portfolio Access Control is off.
* Findings go on to DefectDojo (MCO-66): Dependency-Track pushes each linked release on its own
  schedule; `dtrack-upload.sh` links new releases when `DTRACK_DEFECTDOJO_ENGAGEMENT_ID` is set. See `docs/defectdojo.md`, section 5.2.
* Plain HTTP inside the homelab network, like Nexus and SonarQube.
