# Deploying to K3s

`DEPLOY_STRATEGY=K3S` is the default on GitLab, GitHub and Azure DevOps (MCO-93). CI does not touch the cluster: it commits the verified image digest to the branch [`gitops/homelab`](https://github.com/opstime-labs/mission-control/tree/gitops/homelab), Argo CD applies that commit, and Kyverno checks the image signature as it enters the cluster. `ANSIBLE` is still there as a choice, and both can run on the same Raspberry Pi: the Ansible ingress uses port 8085, K3s uses 30085.

**Status:** in use on the homelab since 2026-12-27, on a Raspberry Pi 400 (arm64). [GitHub #325](https://github.com/opstime-labs/mission-control/actions/runs/52159801995), Azure DevOps build 112 (seen by the maintainer, no public link) and [GitLab #179](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3253050193) each deployed through Argo CD that day, one after the other, and passed the health probe. `setup-gitops.sh check` passed there too: Kyverno accepted the running image and refused an unsigned one. Rollback, a deploy with several nodes, and Kyverno or a node being down were tested only on a throwaway 3-node cluster in Docker (K3s v1.36.4+k3s1, amd64).

```mermaid
flowchart LR
    CI["CI: scan, sign, approve,<br/>verify the signature"] -- "commit the digest" --> GIT["Branch gitops/homelab"]
    subgraph K3s
        ARGO["Argo CD"] --> API["API server"]
        API -- "is it signed?" --> KYV["Kyverno"]
        API --> PI["Raspberry Pi:<br/>sensor gateway"]
    end
    GIT -- "read every 60 s" --> ARGO
    KYV -- "read the signature" --> NEXUS["Nexus"]
    CI -. "read-only: is it running?" .-> API
```

## How a deploy works

1. The same steps as every release come first: scans, signing, approval, and `verify-before-deploy.sh`.
2. [`deploy-k3s.sh`](../ci/scripts/deploy/deploy-k3s.sh) stops if a labelled node is not Ready, if Argo CD is not set up, or if there is no image digest.
3. It fills in [`sensor-gateway.yaml`](../infra/k3s/sensor-gateway.yaml) and commits it to `gitops/homelab`, with a link to the pipeline. The branch is the deploy history: one commit for each deploy or rollback.
4. Argo CD applies the commit. The workload is a DaemonSet: each labelled Pi runs one gateway. The new pod starts next to the old one, which stops only when the new one is ready.
5. If the cluster refuses the release or a pod does not become ready, the script commits the previous state back and the job fails.
6. [`verify-and-recover.sh`](../ci/scripts/deploy/verify-and-recover.sh) probes every node and runs ZAP on the first. If a probe fails, it rolls back in the same way and the pipeline shows the usual "degraded" warning.

Compared with the Ansible path there is no 503 lock after a failed rollback, and no temperature, disk or `/dev/i2c-1` check. The container does not get the I2C device on either path, so `hardwarePresent` is `false` on both.

## Security controls

| Control | What it does | Where |
| :--- | :--- | :--- |
| Signature check at the target | Kyverno refuses an image without a valid signature from the release key. It refuses the DaemonSet itself, so the running release is not touched | [`image-signature-policy.yaml`](../infra/k3s/gitops/image-signature-policy.yaml), key from `ci/keys/cosign.pub` |
| No write access for CI | The CI account can read the workload, its pods, logs, events, the nodes and the state of one Argo CD application. It can change nothing | RBAC in [`platform.yaml`](../infra/k3s/platform.yaml) and [`access.yaml`](../infra/k3s/gitops/access.yaml) |
| Fenced Argo CD | It can change DaemonSets in one namespace, from one repository. It cannot touch the policies, RBAC, Service or secrets, so a bad commit cannot switch a guardrail off | [`application.yaml`](../infra/k3s/gitops/application.yaml), [`access.yaml`](../infra/k3s/gitops/access.yaml) |
| Drift correction | A change made by hand to the workload is put back | `selfHeal` in `application.yaml` |
| Image policy | The API server refuses every image except ours, and ours only by digest. Works without Kyverno | `ValidatingAdmissionPolicy` in `platform.yaml` |
| Pinned installs | The Argo CD and Kyverno manifests are checked against a SHA-256 before they are applied | [`sources.sha256`](../infra/k3s/gitops/sources.sha256) |
| Expiring token, pinned CA and host key | The cluster token is valid for 90 days. CI talks only to this cluster and to the real GitHub | [`k3s-access.sh`](../ci/scripts/lib/k3s-access.sh), [`gitops.sh`](../ci/scripts/lib/gitops.sh), `ci/keys/` |
| Pod Security `restricted` | Refuses root, privileged pods, host paths and added capabilities | Namespace label |
| Hardened pod | Read-only root filesystem, no capabilities, seccomp, memory limit, no API token | `sensor-gateway.yaml` |
| Network policy | Traffic in on 8080 only, nothing out | `platform.yaml` |
| Manifest scan | HIGH/CRITICAL misconfigurations stop the pipeline | [IaC scan](iac-scanning.md) |

Limits:

* The check happens at the cluster's API server, before the Pi pulls the image. The Pi itself does not check the signature; it pulls by the digest that was checked.
* Kyverno checks the signature only, not the SBOM or the age of a release. Someone with the deploy key could put an older, signed release back.
* The deploy key can write to every branch that has no protection rule, because GitHub cannot limit it to one. `main` is protected.
* With Kyverno or Nexus down, nothing new is admitted to this namespace. Running pods keep running, and other namespaces are not affected. A cluster admin can switch the check off: Kyverno removes its webhooks when it is scaled to zero. The "only our image, only by digest" policy stays.
* The Argo CD image is pinned by version, not by digest. Kyverno and redis are pinned by digest.
* Each image is signed twice, in cosign's new and old format, because Kyverno 1.20 cannot fetch the new one from a plain-HTTP registry. Now that Nexus has TLS, the old format can go once the cluster trusts the homelab CA ([nexus-tls.md](nexus-tls.md), [`sign-image.sh`](../ci/scripts/sign/sign-image.sh)).
* The CI token and the deploy key are stored secrets, not OIDC.
* The nodes and Kyverno check the certificate of Nexus against the homelab CA. When that CA is replaced, run `prepare-node.sh` and `setup-gitops.sh apply` again.
* The control plane is one node, and Argo CD and Kyverno run there with one replica each.
* Jenkins has no `K3S` option, on purpose: it does not sign its images, so Kyverno would refuse them.

## Set up

On each Pi that should run the gateway, from a checkout of this repository:

```bash
sudo infra/k3s/prepare-node.sh
```

On `homelab-node1`:

```bash
infra/k3s/setup-cluster.sh apply rpi-400          # asks for a Nexus user; name more nodes to add them
infra/k3s/setup-gitops.sh apply                   # Argo CD, Kyverno and the signature policy; used about 300 MB of memory on the test cluster
infra/k3s/setup-cluster.sh ca > ci/keys/k3s-server-ca.crt    # public; only after a new cluster: commit it in a pull request
infra/k3s/setup-cluster.sh token                  # secret; paste it only into the CI settings
```

If `setup-gitops.sh` asks for `NEXUS_IP`, give it the LAN address of Nexus: pods cannot use the node's `/etc/hosts`.

The deploy key, on your own machine:

```bash
ssh-keygen -t ed25519 -N '' -C mission-control-gitops -f gitops_key
base64 -w0 gitops_key                             # secret; paste it only into the CI settings
```

Add `gitops_key.pub` in GitHub under Settings, Deploy keys, with **Allow write access**. Then delete both files.

| Secret | Value | GitLab | GitHub | Azure DevOps |
| :--- | :--- | :--- | :--- | :--- |
| `K3S_DEPLOY_TOKEN` | Output of `setup-cluster.sh token` | Masked, protected variable | Actions secret | Secret pipeline variable |
| `GITOPS_DEPLOY_KEY` | Output of `base64` | Masked, protected variable | Actions secret | Secret pipeline variable |

To use another method, choose `DEPLOY_STRATEGY` when you start a GitLab or Azure pipeline. On GitHub, set the Actions repository variable `DEPLOY_STRATEGY`. A GitHub run started by hand never deploys, because Vault gives the signing keys only to a push to `main` ([signing and keys](signing-and-keys.md)).

After the first deploy, prove the signature check:

```bash
infra/k3s/setup-gitops.sh check                   # the running image is accepted, an unsigned one is refused
```

## Operate

```bash
git log origin/gitops/homelab                                       # what was deployed, when, and by which pipeline
kubectl -n argocd get application mission-control                   # Synced and Healthy?
kubectl -n argocd port-forward svc/argocd-server 8443:443           # web page on https://localhost:8443, user "admin"
infra/k3s/setup-gitops.sh password                                  # its first password
kubectl -n mission-control get pods -o wide                         # one pod per labelled node
curl http://10.0.0.163:30085/health
kubectl label node <node> mission-control/sensor-gateway=true       # add a node
kubectl label node <node> mission-control/sensor-gateway-           # take a node out
infra/k3s/setup-cluster.sh revoke                                   # makes every CI token invalid
```

**Roll back by hand:** `git revert` the last deploy commit on `gitops/homelab` and push it ([steps](https://github.com/opstime-labs/mission-control/blob/gitops/homelab/README.md#rolling-back)). `kubectl rollout undo` does not last, because Argo CD puts the state from Git back.

**Remove everything:** `kubectl delete -f infra/k3s/platform.yaml` and `kubectl delete namespace argocd kyverno`. Then delete the webhooks Kyverno leaves behind: `kubectl delete validatingwebhookconfigurations,mutatingwebhookconfigurations -l webhook.kyverno.io/managed-by=kyverno`.

`teardown-sil.sh` used to stop K3s on the Pi and take it out of the cluster. It now leaves a node with an active or enabled `k3s-agent` alone, unless you add `--remove-k3s`.

## Test

`ci/tests/k3s-deploy-test.sh` builds the throwaway cluster, with its own Git server, registry and signing key. It checks deploys, both kinds of rollback, an unsigned release, a change by hand, a bad commit on the deploy branch, a node that is down, Kyverno down, and the limits of the CI account. No pipeline runs it, because it needs privileged containers.
