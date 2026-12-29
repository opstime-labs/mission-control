# Pinned public keys (trust anchors)

The verify job trusts only the public keys in this folder. Private keys never enter the repo.

| File | Verifies | Private key lives in |
|---|---|---|
| `cosign.pub` | Container image signatures (by digest) | Vault transit key `cosign` (ECDSA P-256), non-exportable, used via `hashivault://cosign`. Fingerprint `f948d8d0e192d072` |
| `cosign-l2-retired.pub` | Images signed before step 4 only. Not used by the pipeline | Retired: CI variables deleted |
| `release-blob.pub` | Raw release tarball `.sig` | Vault transit key `release-blob`, non-exportable (Level 3). Fingerprint `79e3f770e9e3db2e` |
| `firmware.pub` | Firmware images made before MCO-97 only. The pipeline and the Pi use `firmware-root.crt` instead | Vault transit key `firmware` (MCO-80), non-exportable. Fingerprint `31ed799759508140` |
| `firmware-root.crt` | Certificates that sign the firmware image (MCO-97, [firmware-signing.md](../../docs/firmware-signing.md)). Its presence switches the pipeline to certificates. SHA-256 `B8:87:76:9B:71:69:01:5C:88:57...` | Offline, encrypted with a passphrase |
| `timestamp-root.crt` | Timestamps on firmware signatures (MCO-97). DigiCert Trusted Root G4, SHA-256 `55:2F:7B:DC:F1:A7:AF:9E...`, copied from the Mozilla CA bundle in Ubuntu | DigiCert |
| `homelab-ca.crt` | TLS certificates of `vault.homelab.local` and `nexus.homelab.local` (CA SHA-256 `5A:04:6E:AE:51:89:78:2C...`) | CA private key kept offline (`infra/vault/README.md`, [nexus-tls.md](../../docs/nexus-tls.md)) |
| `k3s-server-ca.crt` | TLS certificate of the K3s API server (MCO-87). CA SHA-256 `00:39:B7:B7:2D:BB:DD:A0...`, see [k3s-deployment.md](../../docs/k3s-deployment.md) | CA private key on the K3s control-plane node |
| `release-blob-l2-retired.pub` | Tarballs signed before Level 3 only. Not used by the pipeline | Retired: CI variable deleted, private key destroyed |
| `github_known_hosts` | SSH host key of github.com, for commits to the deploy branch (`ci/scripts/lib/gitops.sh`, MCO-93). Fingerprint `SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU`, as GitHub publishes it | GitHub |
| `sil_known_hosts` | SSH host key of the SIL node, for deploy, rollback and fail-safe (`ci/scripts/lib/sil-access.sh`, ssh and Ansible) | `/etc/ssh/ssh_host_ed25519_key` on the Pi, never leaves it |

## Setup
Both keys are created inside Vault by `infra/vault/bootstrap.sh` and exported as public only with `ci/scripts/sign/vault-export-pubkey.sh` (runbook step 4). Check a fingerprint: `openssl pkey -pubin -in <file> -outform DER | sha256sum | cut -c1-16`.

SIL host key (`sil_known_hosts`): one line, `sil-target.homelab.local,<Pi IP> ssh-ed25519 AAAA...`. List every name a pipeline may pass as `DEPLOY_TARGET_HOST`. Build it from `ssh-keyscan -t ed25519 sil-target.homelab.local`, then check out of band that `ssh-keygen -lf ci/keys/sil_known_hosts` matches `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` run on the Pi's console. If the Pi is reflashed, its key changes: deploys fail with "Host key verification failed" until this file is updated through a reviewed PR.

Never paste private key values into chat, issues or logs.

## Why this matters
A public key fetched next to the artifact proves nothing: an attacker would ship their own.
Here the anchor is pinned in Git, and changes to `ci/keys/` should require review.

## Known limits
- No signing key is stored in GitLab. CI can only ask Vault to sign, from protected main, with a 5-minute token.
- One key per purpose, no expiry or revocation list yet.
- The `ci_controller` playbooks in `infra/ansible/`, run by hand, still use trust on first use (`accept-new`), and `ansible/ansible.cfg` turns the host key check off for playbooks started by hand, such as `provision_sil.yml`. Only the release pipelines pin the host key.
- Verification runs on the CI runner, and with K3s again in the cluster: Kyverno uses `cosign.pub` too, so after a key change run `infra/k3s/setup-gitops.sh apply` again. The Pi pulls by the verified digest but does not re-verify on device.
