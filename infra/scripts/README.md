# infra/scripts

Host-side scripts that run **on the SIL target** (Raspberry Pi 400), not in CI.

| Script | What it does | Who runs it |
| :--- | :--- | :--- |
| `deploy.sh` | Standalone SSH fallback deploy: blue/green without Ansible. Starts the new image on the standby slot, health-checks it, then switches NGINX | `ci/scripts/deploy/deploy-sil.sh ssh` copies it to the node and runs it |
| `teardown-sil.sh` | Resets the node to a clean baseline: stops services, purges containers, removes stale CNI bridges | By hand, see [`docs/sil-runbook.md`](../../docs/sil-runbook.md) |

The watchdog install notes moved to [`ansible/roles/sil_node_baseline/README.md`](../../ansible/roles/sil_node_baseline/README.md), next to the script they describe.
