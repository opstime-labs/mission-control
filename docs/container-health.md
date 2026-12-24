# Container health in Grafana (MCO-89)

A second Grafana page, next to the [security metrics](security-metrics.md): which pods run, how often they restarted and why, and how close each container is to its CPU and memory limit.

**Status:** in use on the homelab since 2026-12-24, with `homelab-node1` (amd64) and a Raspberry Pi 400 (arm64). `setup-monitoring.sh check` passed there. A crashing pod, an OOM kill and a missing kube-state-metrics were tested only on a throwaway K3s node.

<a href="assets/container-health-dashboard.png"><img src="assets/container-health-dashboard.png" width="640" alt="Grafana page with 12 running pods on two ready nodes, no restarts, 9 containers without a memory limit, a table of containers, and charts of memory, CPU and throttling"></a>

Homelab, 2026-12-24, first version of the page. kube-state-metrics had just started, so the charts that need limits begin at the right edge.

```mermaid
flowchart LR
    subgraph K3s
        A["cAdvisor<br/>in the kubelet of every node"] -- "CPU and memory use" --> P["Prometheus<br/>(already there)"]
        S["kube-state-metrics"] -- "limits, restarts, status" --> P
        P --- API["API server"]
    end
    API -- "read-only token, TLS" --> G["Grafana :8093<br/>infra/metrics"]
```

## Why two sources

* **cAdvisor** measures what a container uses. The kubelet on every K3s node contains it, so nothing is installed.
* **kube-state-metrics** knows what Kubernetes knows: limits, restarts, status, the reason of the last stop. [`monitoring.yaml`](../infra/k3s/monitoring.yaml) adds it. Version 2.20 is the one built for Kubernetes 1.36.

"Memory of limit" needs both: use from cAdvisor, divided by the limit from kube-state-metrics.

## What to look for

| Panel | Meaning |
| :--- | :--- |
| Pods not ready | Fail their readiness check, or their node is lost |
| Killed for memory | The last stop was an OOM kill: the limit is too low, or the program leaks |
| No memory limit | One such container can use up its node. On the homelab: Prometheus, ingress-nginx and parts of K3s itself, not the gateway |
| Restarts, last stop | The table counts since the pod was created, the number at the top only in the selected time. "Unknown" usually means that the whole node restarted |
| Memory, share of the limit | At 100% the container is killed |
| CPU, share of the limit; throttling | At 100% the container is slowed down, not killed |

A number is 0 only when kube-state-metrics answers. If it is gone, the page shows "No data".

## Security controls

* **Prometheus gets no port on the LAN,** because it has no login of its own. Grafana goes through the Kubernetes API server, which checks a token.
* **That token can do one thing:** `get` on the Prometheus Service. It cannot read any Kubernetes object or send Prometheus a write. It is valid for 90 days and can be revoked.
* **kube-state-metrics can list pods and nodes only.** Upstream's example role also covers Secrets. Listing pods does show their environment variables, so passwords belong in a Secret reference.
* **Its pod** is pinned by digest and has no root, no capabilities and a read-only filesystem. Only pods in its own namespace can reach it.

Trivy reports KSV-0125 (MEDIUM, "untrusted registry") for `registry.k8s.io`, which is the Kubernetes project's own registry.

## Set up

Needs the Prometheus Helm chart as `prometheus-server` in the namespace `monitoring`, with its default scrape jobs. On `homelab-node1`:

```bash
infra/k3s/setup-monitoring.sh apply
infra/k3s/setup-monitoring.sh token            # goes into infra/metrics/.env, not on the screen
(cd infra/metrics && docker compose up -d)
infra/k3s/setup-monitoring.sh check            # ends with CHECK PASSED; allow two minutes after "apply"
```

Then open `http://grafana.homelab.local:8093/d/container-health`.

Every 90 days: `token` and `docker compose up -d` again. After that date the page shows an error, and nothing else is affected.

If `check` cannot connect at all, a firewall on the host may stop containers from reaching port 6443.

## Limits

* Pods in K3s only. Containers that Docker runs directly (DefectDojo, Nexus, the Ansible slots on the Pi) would need a separate cAdvisor.
* The history is lost when the Prometheus pod is replaced: on the homelab it has no persistent volume.
* No alerts. Prometheus collects once a minute, so a short peak can be missed.
* Prometheus runs in the cluster it watches: when the control plane is down, this page is too.

## Test

`ci/tests/container-health-test.sh` starts a K3s node, a small Prometheus and the real Grafana. It creates a busy pod, a crashing one, one killed for memory and one without limits, and compares every dashboard query with the known answer. It also checks that both accounts are refused everything else. No pipeline runs it. CPU throttling is checked only on a host that enforces CPU limits, which the sandbox used on 2026-12-24 did not.
