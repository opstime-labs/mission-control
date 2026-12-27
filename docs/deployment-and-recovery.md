# Deployment and recovery

The default deploy method is K3s with Argo CD: see [deploying to K3s](k3s-deployment.md). This page is about the Ansible path (`DEPLOY_STRATEGY=ANSIBLE`, and the default in Jenkins).

On this path the Raspberry Pi runs two copies of the service, blue and green, behind NGINX on port 8085. One serves traffic and the other is the stopped previous version, ready for rollback.

## Deploy

The [`blue_green` role](../ansible/roles/blue_green/tasks/main.yml) does this:

1. **Pre-flight checks.** Stop unless `/dev/i2c-1` and `/dev/gpiomem` exist, `/opt` has 1 GB free and the CPU is at or below 75°C.
2. **Pick the idle slot** and pull the image by the digest that CI verified.
3. **Start it and wait** until its own health check passes.
4. **Switch traffic.** Write the NGINX route, test the configuration, then reload without dropping connections.
5. **Keep the old slot** stopped, and record the active slot on disk.

An SSH-only script ([`deploy.sh`](../infra/scripts/deploy.sh)) is the fallback. It deploys by tag, not by digest.

## Recover

| Level | Trigger | Action | Code |
| :--- | :--- | :--- | :--- |
| 1. Roll back | The probe after deploy fails | Start the previous slot and switch NGINX back; the pipeline shows a warning | [`rollback.yml`](../ansible/rollback.yml) |
| 2. Fail safe | Rollback fails too | Answer 503, save logs, and lock the node until someone investigates | [`fail_safe.yml`](../ansible/fail_safe.yml) |
| 3. Watchdog | 3 failed local probes, 5 seconds apart, even with CI unreachable | Do level 1, then level 2, from the Pi itself | [`sil-watchdog.sh`](../ansible/roles/sil_node_baseline/files/sil-watchdog.sh) |

After level 2 the next deploy starts again on the blue slot.

## Try the recovery paths

On the lab Pi only; the second one takes the service down.

* **Rollback:** stop the active container (for example `docker stop mc-blue`). The watchdog should switch to the other slot after about 15 seconds.
* **Fail-safe:** run the pipeline with `HEALTH_CHECK_ENDPOINT` set to a path that doesn't exist, such as `/healthx`. The probe fails before and after the rollback, so the node locks with a 503.

Commands for daily operation and for leaving the locked state are in the [SIL runbook](sil-runbook.md).
