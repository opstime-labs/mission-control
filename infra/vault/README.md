# Vault on the homelab mini PC (Level 3 release signing)

Vault holds the release signing key. CI never sees the key: a job logs in with its
GitLab ID token, gets a 5-minute token that can only sign with `release-blob` (tarball manifest)
and `cosign` (image), and gets signatures back. Tested end to end in Docker with `ci/tests/vault-gitlab-jwt-test.sh`.

Licence note: Vault Community is under the Business Source License (BSL 1.1). Internal
use like this is fine. OpenBao is the open-source (MPL) fork if that ever matters.

## 1. TLS (on your workstation)
```bash
infra/vault/tls/make-homelab-ca.sh ~/mc-vault-tls 10.0.0.182
scp ~/mc-vault-tls/server/* chand@10.0.0.182:/tmp/vault-tls/
# Move ~/mc-vault-tls/ca/ca.key OFF the workstation disk (encrypted USB or password manager).
# Commit ~/mc-vault-tls/ca/ca.crt as ci/keys/homelab-ca.crt (public, done in step 3).
```

## 2. Host folders and start (on the mini PC)
The 2.x image runs as uid 100 / gid 1000 (`vault`) and does not fix permissions itself.
```bash
sudo mkdir -p /opt/vault/{data,tls,logs}
sudo mv /tmp/vault-tls/* /opt/vault/tls/
sudo chown -R 100:1000 /opt/vault
sudo chmod 700 /opt/vault/data && sudo chmod 640 /opt/vault/tls/vault.key
echo "10.0.0.182  vault.homelab.local" | sudo tee -a /etc/hosts
docker compose -f infra/vault/compose.yml up -d
docker exec vault vault status      # Initialized false, Sealed true
```

## 3. Initialise and unseal (once)
```bash
docker exec -it vault vault operator init -key-shares=3 -key-threshold=2
```
This prints 3 unseal keys and a root token **once**. Store each unseal key separately
(e.g. password manager + printed copy). Never in the repo, chat, or CI. Any 2 of 3 unseal.
```bash
docker exec -it vault vault operator unseal    # paste key 1 at the prompt (not as an argument)
docker exec -it vault vault operator unseal    # paste key 2
```

## 4. Bootstrap (once, idempotent)
```bash
export VAULT_ADDR=https://vault.homelab.local:8200 VAULT_CACERT=/opt/vault/tls/ca.crt
read -rs VAULT_TOKEN && export VAULT_TOKEN       # root token, typed, not in shell history
export GITLAB_PROJECT_ID=<numeric id from GitLab > Settings > General>
export GITHUB_REPOSITORY_ID=1409129642   # optional second signer (gh api repos/OWNER/REPO --jq .id); Vault needs outbound HTTPS to token.actions.githubusercontent.com
export AZURE_ORG_ID=<org GUID> AZURE_PROJECT_ID=<project GUID> AZURE_DEFINITION_ID=2   # optional third signer (values from ci/azure/oidc-claims-probe.yml); Vault needs outbound HTTPS to vstoken.dev.azure.com
export VAULT_CLI="docker exec -i -e VAULT_TOKEN vault vault"
infra/vault/bootstrap.sh
TRANSIT_KEY=release-blob ci/scripts/sign/vault-export-pubkey.sh /tmp/release-blob.pub   # -> ci/keys/release-blob.pub
TRANSIT_KEY=cosign       ci/scripts/sign/vault-export-pubkey.sh /tmp/cosign.pub         # -> ci/keys/cosign.pub
docker exec -e VAULT_TOKEN vault vault token revoke -self                          # retire root
unset VAULT_TOKEN
```
Need admin again later: see "Break-glass root" below.

Certificates for firmware signing (MCO-97) have their own setup script, `setup-firmware-pki.sh`: [firmware-signing.md, section 8](../../docs/firmware-signing.md#8-signing-with-certificates-mco-97-not-switched-on-yet).

## Break-glass root (re-run bootstrap, rotate keys)
Vault 2.x requires a token even for `generate-root` (HCSEC-2026-08). With root revoked, allow it
temporarily from the host (whoever can edit the config on the mini PC already has full control):
```bash
echo 'enable_unauthenticated_access = ["generate-root"]' >> infra/vault/config/vault.hcl
docker kill -s HUP vault                                    # reload config, Vault stays unsealed
docker exec vault vault operator generate-root -init       # note Nonce + OTP
docker exec -it vault vault operator generate-root -nonce=<nonce>   # paste unseal key 1 at the prompt
docker exec -it vault vault operator generate-root -nonce=<nonce>   # paste unseal key 2 -> Encoded Token
docker exec vault vault operator generate-root -decode=<encoded token> -otp=<otp>   # -> hvs... root token
git checkout infra/vault/config/vault.hcl && docker kill -s HUP vault   # close the door again
```
Use the token as in step 4 (`read -rs VAULT_TOKEN`), do the work, then `vault token revoke -self`.
Tested against the 2.2.2 container: root issued, revoked, and `generate-root` denied again after the reload.

## Operations
| Event | What happens | Action |
|---|---|---|
| Mini PC reboot / container restart | Vault starts **sealed**; healthcheck unhealthy; signing jobs fail (fail closed) | Unseal with 2 keys |
| Backup | Raft data is encrypted, useless without unseal keys | `vault operator raft snapshot save` (admin token) |
| Who signed what | `/opt/vault/logs/audit.log`, one line per request, values HMAC'd | rotate with logrotate |
| Suspected compromise of CI | Tokens die in 5 min | Disable the role: `vault delete auth/jwt-gitlab/role/mission-control-release` (GitHub: `auth/jwt-github/...`, Azure: `auth/jwt-azure/...`) |

## Known limits
- Single node, Shamir unseal by hand. Production would use an HA cluster with auto-unseal from a cloud KMS or HSM.
- The key is protected by Vault software, not hardware (FIPS 140 level 1 at best). An HSM-backed key (Vault Enterprise managed keys, cloud KMS) is the production answer.
- No `token_bound_cidrs` yet: the 5-minute token works from any host that can reach Vault.
