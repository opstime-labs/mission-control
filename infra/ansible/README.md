# infra/ansible

Provisions the **CI controller** (homelab mini PC) with the self-hosted runners for GitLab, GitHub Actions and Azure DevOps.
Run by hand from the repo root, once per runner:

```bash
source .env && ansible-playbook -i infra/ansible/inventory.ini infra/ansible/setup_gitlab_runner.yml \
  --private-key ~/.ssh/id_ed25519 -K
```

| Playbook | Installs |
| :--- | :--- |
| `setup_gitlab_runner.yml` | GitLab shell runner, plus a docker-executor scanner runner (no Docker socket, not privileged) |
| `setup_gh_actions_runner.yml` | GitHub Actions self-hosted runner |
| `setup_azdo_agent.yml` | Azure DevOps self-hosted agent |

Registration tokens come from environment variables (see `group_vars/ci_controller/vars.yml`), never from
files in the repo. The SIL target's playbooks (deploy, rollback, fail-safe, provisioning) stay in
[`ansible/`](../../ansible/), which the pipelines call.
