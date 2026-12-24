# Deploying to K3s

`DEPLOY_STRATEGY=K3S` deploys the verified image to labelled nodes of the homelab K3s cluster (MCO-87). `ANSIBLE` stays the default, and both can run on the same Raspberry Pi: the Ansible ingress uses port 8085, K3s uses 30085.

**Status:** in use on one real node, a Raspberry Pi 400 (arm64). [GitLab #169](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3244988659) updated it to a new release and passed the health probe and the ZAP scan. [GitHub #312](https://github.com/opstime-labs/mission-control/actions/runs/51669982468) and an Azure DevOps run did the same on 2026-12-24. Rollback, the refused images and several nodes at once are tested only on a throwaway 3-node cluster in Docker (K3s v1.36.4+k3s1, amd64).

## How a deploy works

1. The same steps as every release come first: scans, signing, approval, and `verify-before-deploy.sh`.
2. [`deploy-k3s.sh`](../ci/scripts/deploy/deploy-k3s.sh) stops if a labelled node is not Ready, or if there is no image digest.
3. It applies [`sensor-gateway.yaml`](../infra/k3s/sensor-gateway.yaml), a DaemonSet: each labelled Pi runs one gateway. The new pod starts next to the old one, which stops only when the new one is ready.
4. If a pod does not become ready, the script puts the previous release back and the job fails.
5. [`verify-and-recover.sh`](../ci/scripts/deploy/verify-and-recover.sh) probes every node and runs ZAP on the first. If a probe fails, it rolls back and the pipeline shows the usual "degraded" warning.

Compared with the Ansible path there is no 503 lock after a failed rollback, and no temperature, disk or `/dev/i2c-1` check. The container does not get the I2C device on either path, so `hardwarePresent` is `false` on both.

## Security controls

| Control | What it does | Where |
| :--- | :--- | :--- |
| Least-privilege CI account | Can create and change DaemonSets in one namespace, read its pods, logs and events, and read nodes. It cannot read secrets, create pods directly, delete, or use another namespace | RBAC in [`platform.yaml`](../infra/k3s/platform.yaml) |
| Expiring token | Valid for 90 days, can be revoked. On the runner's disk only while the script runs | [`setup-cluster.sh`](../infra/k3s/setup-cluster.sh), [`k3s-access.sh`](../ci/scripts/lib/k3s-access.sh) |
| Pinned cluster CA | CI talks only to this cluster's API server | `ci/keys/k3s-server-ca.crt` |
| Image policy | The API server refuses every image except ours, and ours only by digest. This holds for a stolen CI token too | `ValidatingAdmissionPolicy` in `platform.yaml` |
| Pod Security `restricted` | Refuses root, privileged pods, host paths and added capabilities | Namespace label |
| Hardened pod | Read-only root filesystem, no capabilities, seccomp, memory limit, no API token | `sensor-gateway.yaml` |
| Network policy | Traffic in on 8080 only, nothing out | `platform.yaml` |
| Manifest scan | HIGH/CRITICAL misconfigurations stop the pipeline | [IaC scan](iac-scanning.md) |

Limits:

* The cluster does not check the cosign signature. CI does, right before the deploy. Checking it at admission needs an extra controller, such as Kyverno or the Sigstore policy controller.
* The CI token is a stored secret. Kubernetes can accept the CI tool's OIDC token instead, as Vault does here; that is the next step.
* Nexus speaks plain HTTP, so the pull secret crosses the private network unencrypted.
* The control plane is one node.
* Jenkins has no `K3S` option, on purpose: it does not sign or verify images.

## Set up

On each Pi that should run the gateway, from a checkout of this repository:

```bash
sudo infra/k3s/prepare-node.sh
```

On `homelab-node1`:

```bash
infra/k3s/setup-cluster.sh apply rpi-400          # asks for a Nexus user; name more nodes to add them
infra/k3s/setup-cluster.sh ca > ci/keys/k3s-server-ca.crt    # public; only after a new cluster: commit it in a pull request
infra/k3s/setup-cluster.sh token                  # secret; paste it only into the CI settings
```

Store the token as `K3S_DEPLOY_TOKEN`: in GitLab a masked and protected CI/CD variable, in GitHub an Actions secret, in Azure a secret pipeline variable. Then choose K3s:

* **GitLab and Azure:** start a pipeline on `main` with `DEPLOY_STRATEGY` set to `K3S`.
* **GitHub:** set the Actions repository variable `DEPLOY_STRATEGY` to `K3S`. Every push to `main` that is approved then deploys to K3s, until you delete the variable or set it to `ANSIBLE`. A run started by hand never deploys, because Vault gives the signing keys only to a push to `main` ([signing and keys](signing-and-keys.md)).

## Operate

```bash
kubectl -n mission-control get pods -o wide                         # one pod per labelled node
curl http://10.0.0.163:30085/health
kubectl label node <node> mission-control/sensor-gateway=true       # add a node
kubectl label node <node> mission-control/sensor-gateway-           # take a node out
infra/k3s/setup-cluster.sh revoke                                   # makes every CI token invalid
kubectl delete -f infra/k3s/platform.yaml                           # removes everything this target added
```

`teardown-sil.sh` used to stop K3s on the Pi and take it out of the cluster. It now leaves a node with an active or enabled `k3s-agent` alone, unless you add `--remove-k3s`.

## Test

`ci/tests/k3s-deploy-test.sh` builds the throwaway cluster and checks the deploys, both kinds of rollback, a node that is down, and the limits of the CI account. No pipeline runs it, because it needs privileged containers.
