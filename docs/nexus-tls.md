# Nexus over HTTPS (MCO-95)

Nexus holds the images, raw releases and NuGet packages. It ran on plain HTTP. Now nginx answers on the same two ports with TLS and passes requests on to Nexus.

```mermaid
flowchart LR
    C["CI, K3s, Pi, browser"] -- "HTTPS<br/>8081 UI, NuGet, raw / 8082 images" --> T["nginx<br/>nexus-tls"]
    T -- "HTTP inside one Docker network" --> N["Nexus<br/>no published ports"]
    N --> D["/opt/nexus-data"]
```

| Decision | Why |
| :--- | :--- |
| Same ports, 8081 and 8082 | `nexus.homelab.local:8082/...` is part of every image name: digest pins, the Kyverno rule and running pods stay valid |
| HTTP and HTTPS on one port during the move | Clients could move one by one, and the nginx log showed who still used HTTP. Closed in step 4 |
| nginx, not TLS inside Nexus | Sonatype's advice too. Nexus would need extra ports for HTTPS and a Java keystore |
| Certificate from the existing homelab CA | CI already pins that CA for Vault (`ci/keys/homelab-ca.crt`) |
| No HSTS header | Browsers would apply it to every port of the name, and SonarQube is still `http://nexus.homelab.local:9000` |

## Step 1: certificate

On the machine that can read the CA key (the USB stick, not the mini PC):

```bash
infra/tls/issue-server-cert.sh /path/to/ca.key nexus.homelab.local 10.0.0.182 ~/nexus-tls
scp ~/nexus-tls/nexus.key ~/nexus-tls/nexus.crt chand@10.0.0.182:/tmp/
rm -r ~/nexus-tls
```

The script refuses a key that does not belong to `ci/keys/homelab-ca.crt`. On the mini PC:

```bash
sudo install -d -o 101 -g 101 -m 700 /opt/nexus-tls        # 101 = nginx in the container
sudo install -o 101 -g 101 -m 400 /tmp/nexus.key /opt/nexus-tls/nexus.key
sudo install -o 101 -g 101 -m 444 /tmp/nexus.crt /opt/nexus-tls/nexus.crt
rm /tmp/nexus.key /tmp/nexus.crt
```

## Step 2: switch

Pick a moment without a running pipeline. From the repository on the mini PC:

```bash
sudo infra/nexus/switch.sh check     # changes nothing
sudo infra/nexus/switch.sh apply
```

`apply` copies the data to `/opt/nexus-backup` while Nexus runs, stops Nexus, copies what changed, and starts the **same Nexus image** (by digest, saved in `infra/nexus/.env`) behind nginx. Nexus is down for that second copy and its own start. If anything fails, the old container comes back by itself.

Since step 4 the repository's nginx takes HTTPS only. On the homelab, HTTP still worked at this point, so the clients could move later. To go back:

```bash
sudo infra/nexus/switch.sh rollback
```

Both containers use the same data, so nothing written in between is lost. The old one stays, stopped, as `nexus-before-tls`. **Never start it by hand while the new one runs.** The backup is only for damaged data.

After a few good days: `docker rm nexus-before-tls` and `sudo rm -r /opt/nexus-backup`.

## Step 3: move the clients

The pipelines need no setup: since this change they use `https://` and check the certificate against `ci/keys/homelab-ca.crt` from the repository. A wrong certificate stops the job. The machines and stored settings below are moved once, by hand, in any order.

**1. Docker**, on the mini PC and on the Pi, from a checkout of this repository. No restart is needed:

```bash
sudo install -D -m 644 ci/keys/homelab-ca.crt /etc/docker/certs.d/nexus.homelab.local:8082/ca.crt
```

New Pis get the CA from the Ansible baseline role.

**2. K3s**, on `rpi-400` (restarts the K3s agent; running pods keep running):

```bash
sudo infra/k3s/prepare-node.sh
```

**3. Kyverno**, on the mini PC:

```bash
infra/k3s/setup-gitops.sh apply && infra/k3s/setup-gitops.sh check
```

**4. The NuGet address.** Change `NUGET_SOURCE_URL` from `http://` to `https://` (same host, port and path) in GitLab, GitHub, Azure DevOps and Jenkins (credential `nuget-source-url`).

**5. Metrics collector**, on the mini PC. If `infra/metrics/.env` sets `NEXUS_URL`, change it to `https://nexus.homelab.local:8081`. Then:

```bash
cd infra/metrics && docker compose up -d --build && ./check.sh
```

**6. Browser.** Import `ci/keys/homelab-ca.crt` as a trusted authority, then open `https://nexus.homelab.local:8081`.

## Step 4: close HTTP

Before this step, `check.sh http-clients` has to show nobody for a period with a release on every CI tool.

On the mini PC, after a `git pull`. `--force-recreate` is needed, because a container keeps the old copy of a file that Git replaces:

```bash
docker compose -f infra/nexus/compose.yml up -d --force-recreate --no-deps tls
infra/nexus/check.sh                      # ends with CHECK PASSED; plain HTTP is refused on both ports
```

A request over plain HTTP now gets an error from nginx and never reaches Nexus. The log still shows who tries:

```bash
infra/nexus/check.sh http-clients 24h     # port, client, program
```

Then, on the mini PC and on the Pi, take Nexus off the list in `/etc/docker/daemon.json`, so that Docker checks the certificate:

```json
"insecure-registries": ["127.0.0.0/8"]
```

That is Docker's own default. Write it out: when the line is deleted, a reload keeps the old value. **Reload Docker, do not restart it:** a restart stops the containers, and Vault would then need to be unsealed.

```bash
sudo dockerd --validate --config-file /etc/docker/daemon.json && sudo systemctl reload docker
docker info | grep -A3 'Insecure Registries'     # only 127.0.0.0/8, no nexus.homelab.local
docker login nexus.homelab.local:8082
```

From here on, `switch.sh rollback` is only for an emergency: it brings back a Nexus with plain HTTP only, and the clients use `https://`.

## Operations

| Task | How |
| :--- | :--- |
| Check | `infra/nexus/check.sh`, from any machine with this repository; it also fails 30 days before the certificate expires |
| Renew the certificate (397 days) | Step 1 again, then `docker exec nexus-tls nginx -s reload` |
| Start, stop | `docker compose -f infra/nexus/compose.yml up -d`, `... stop` |
| Upgrade Nexus | Back up `/opt/nexus-data` with Nexus stopped, set the new digest as `NEXUS_IMAGE` in `infra/nexus/.env`, then `up -d`. The database upgrade cannot be undone without the backup |

## Limits

* A client that is set to `http://` by mistake still sends its password over the network once, before nginx refuses it.
* Between nginx and Nexus the traffic is plain HTTP, inside one Docker network on the mini PC.
* The certificate is renewed by hand.

## Tested

[`ci/tests/nexus-tls-test.sh`](../ci/tests/nexus-tls-test.sh), 2026-12-27, with the real Nexus 3.96.4 (the homelab version) and 3.99.2 on throwaway data: the switch, a switch that fails and goes back, HTTPS on both ports, a 600 MB file, image push and pull, and the rollback.

Steps 1 and 2 ran on the homelab on 2026-12-27 (Nexus 3.96.4, 14 GB of data, less than a minute down). The first try found a mistake in our own check and went back to the old container by itself; the second passed.

Step 3 ran on the homelab on 2026-12-27: Kyverno accepted the signed image and refused an unsigned one, and [GitHub run #332](https://github.com/opstime-labs/mission-control/actions/runs/52203127415) published, signed and deployed over HTTPS. Before that, on throwaway systems:

* The CI scripts against a real Nexus 3.96.4 behind this nginx: image build and push, scan, SBOM, signing and attestation with Vault, verify, promote, raw release upload, verify before deploy, evidence bundle, and a NuGet restore. nginx saw no plain HTTP from them. Without the right CA, the ones tried (image verify, SBOM, promote, raw upload, verify before deploy, NuGet) refuse to connect.
* K3s, Argo CD and Kyverno with a registry that speaks only HTTPS: [`ci/tests/k3s-deploy-test.sh`](../ci/tests/k3s-deploy-test.sh). Images are signed once, in cosign's new format; the second signature for Kyverno is gone. Not covered: `prepare-node.sh` itself (it needs systemd) and arm64.

Step 4 ran on the homelab on 2026-12-27 (Nexus 3.96.4): `check.sh` passed with plain HTTP refused on both ports, and Docker on the mini PC and the Pi no longer makes an exception for Nexus. [GitHub run #335](https://github.com/opstime-labs/mission-control/actions/runs/52222542972) then published, signed the image once, and deployed it to the Raspberry Pi 400; Kyverno admitted it, and the API scan passed (120 pass, 0 fail). Azure build 113 and GitLab pipeline 183 deployed over HTTPS before HTTP was closed. A Jenkins run over HTTPS is not recorded yet.

Before that, on throwaway systems: nginx refuses plain HTTP also with a valid login; the CI scripts, the NuGet restore, and the K3s and Kyverno test pass with one signature per image.
