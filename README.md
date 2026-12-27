# gitops/homelab: what runs on the homelab

This branch holds the wanted state of the homelab K3s cluster, not source code. The code is on [`main`](https://github.com/opstime-labs/mission-control).

**Don't edit this branch by hand, and don't merge it into `main`.** The CI pipelines write it, and a change in `homelab/` reaches the Raspberry Pi within about a minute.

## How it works

1. A release passes its gates on GitLab, GitHub or Azure DevOps, and a person approves it.
2. The pipeline writes the image digest into [`homelab/sensor-gateway.yaml`](homelab/sensor-gateway.yaml) and commits it here.
3. Argo CD, in the cluster, sees the commit and applies it.
4. Kyverno checks the image signature. Without a valid one, the cluster refuses the release and the old one keeps running.

## Reading the history

Each deploy or rollback is one commit. Its message names the release, the image digest and the pipeline.

```bash
git log origin/gitops/homelab
```

A release name such as `179-66d340c` is the pipeline number and the commit on `main` it was built from.

## Rolling back

The pipeline does it when the health check after a deploy fails. By hand, revert the last **deploy** commit (not a commit that only changes this file) and push it:

```bash
git switch gitops/homelab && git pull
git log --oneline -- homelab          # the first line is the last deploy
git revert <commit>
git push origin gitops/homelab
```

`kubectl rollout undo` doesn't last, because Argo CD puts the state from this branch back.

## Good to know

- The branch exists only on GitHub. GitLab and Azure DevOps push here too, with a deploy key.
- Argo CD reads only `homelab/`. Each deploy removes any other file from that folder, and leaves this README alone.
- There are no secrets here.

More: [deploying to K3s](https://github.com/opstime-labs/mission-control/blob/main/docs/k3s-deployment.md).
