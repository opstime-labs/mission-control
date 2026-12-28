# Nexus over HTTPS (MCO-95)

Nexus holds the images, raw releases and NuGet packages. It ran on plain HTTP. Now nginx answers on the same two ports with TLS and passes requests on to Nexus.

```mermaid
flowchart LR
    C["CI, K3s, Pi, browser"] -- "HTTPS (and HTTP, until step 4)<br/>8081 UI, NuGet, raw / 8082 images" --> T["nginx<br/>nexus-tls"]
    T -- "HTTP inside one Docker network" --> N["Nexus<br/>no published ports"]
    N --> D["/opt/nexus-data"]
```

| Decision | Why |
| :--- | :--- |
| Same ports, 8081 and 8082 | `nexus.homelab.local:8082/...` is part of every image name: digest pins, the Kyverno rule and running pods stay valid |
| HTTP and HTTPS on one port at first | Clients move one by one. nginx looks at the first bytes of a connection to tell them apart, and logs who still uses HTTP |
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

Clients need no change at this point: HTTP still works. To go back later:

```bash
sudo infra/nexus/switch.sh rollback
```

Both containers use the same data, so nothing written in between is lost. The old one stays, stopped, as `nexus-before-tls`. **Never start it by hand while the new one runs.** The backup is only for damaged data.

After a few good days: `docker rm nexus-before-tls` and `sudo rm -r /opt/nexus-backup`.

## Step 3: move the clients

Not done yet. Pipelines, Docker on the mini PC and the Pi, K3s, Kyverno and the metrics collector get the CA and `https://` addresses in the next change.

## Step 4: close HTTP

Not done yet. When this has shown nobody for a day that included a release on every CI tool, nginx can refuse HTTP:

```bash
infra/nexus/check.sh http-clients 24h     # who still uses HTTP: port, client, program
```

## Operations

| Task | How |
| :--- | :--- |
| Check | `infra/nexus/check.sh`, from any machine with this repository; it also fails 30 days before the certificate expires |
| Renew the certificate (397 days) | Step 1 again, then `docker exec nexus-tls nginx -s reload` |
| Start, stop | `docker compose -f infra/nexus/compose.yml up -d`, `... stop` |
| Upgrade Nexus | Back up `/opt/nexus-data` with Nexus stopped, set the new digest as `NEXUS_IMAGE` in `infra/nexus/.env`, then `up -d`. The database upgrade cannot be undone without the backup |

## Limits

* Until step 4, a client that uses HTTP still sends its password unencrypted.
* Between nginx and Nexus the traffic is plain HTTP, inside one Docker network on the mini PC.
* The certificate is renewed by hand.

## Tested

[`ci/tests/nexus-tls-test.sh`](../ci/tests/nexus-tls-test.sh), 2026-12-27, with the real Nexus 3.96.4 (the homelab version) and 3.99.2 on throwaway data: the switch, a switch that fails and goes back, HTTP and HTTPS on both ports, a 600 MB file, image push and pull, and the rollback. Not yet run on the homelab.
