# shellcheck shell=bash
# Source me: SSH + containerised Ansible access to the SIL node, with secrets on disk only for
# the life of the script (shredded on EXIT).
#
# Env:
#   DEPLOY_HOST_USER DEPLOY_HOST_IP                       required
#   SSH key, one of:  SSH_KEY_FILE (path; Jenkins)  or  SIL_NODE_SSH_KEY (PEM text or base64 of it)
#   Vault password (optional), one of: ANSIBLE_VAULT_PASSWORD_FILE  or  ANSIBLE_VAULT_PASSWORD
#   HOST_WORKSPACE    repo path as the Docker host sees it (default $PWD; Jenkins DooD)
#   DOCKER_NET_FLAGS  network flags for the Ansible container (default --network host)
#   ANSIBLE_IMAGE     default: pinned in ci/tool-images.conf
# Gives: sil_ssh <cmd>, sil_scp <src> <dest-path>, sil_ansible <playbook.yml> [extra args],
#        sil_access_cleanup (already on the EXIT trap; chain it if you set your own trap).
: "${DEPLOY_HOST_USER:?}" "${DEPLOY_HOST_IP:?}"
HOST_WORKSPACE="${HOST_WORKSPACE:-$PWD}"
read -r -a SIL_NET_FLAGS <<< "${DOCKER_NET_FLAGS:---network host}"
# shellcheck source=tool-images.sh
. "$(dirname "${BASH_SOURCE[0]}")/tool-images.sh"   # ANSIBLE_IMAGE (pinned)

# Inside the workspace so the Ansible container can mount it; dot-named and removed on exit.
SIL_SECRETS_REL=".sil-secrets.$$"
SIL_SECRETS="$PWD/$SIL_SECRETS_REL"
sil_access_cleanup() {
  [ -d "$SIL_SECRETS" ] || return 0
  find "$SIL_SECRETS" -type f -exec shred -u -z -n 3 {} + 2>/dev/null || true
  rm -rf "$SIL_SECRETS"
}
trap sil_access_cleanup EXIT
( umask 077; mkdir "$SIL_SECRETS" )

if [ -n "${SSH_KEY_FILE:-}" ]; then
  cp "$SSH_KEY_FILE" "$SIL_SECRETS/id_deploy"
elif [ -n "${SIL_NODE_SSH_KEY:-}" ]; then
  case "$SIL_NODE_SSH_KEY" in
    *"-----BEGIN"*) printf '%s\n' "$SIL_NODE_SSH_KEY" > "$SIL_SECRETS/id_deploy" ;;
    *)              printf '%s' "$SIL_NODE_SSH_KEY" | base64 -d > "$SIL_SECRETS/id_deploy" ;;
  esac
else
  echo "No SSH key: set SSH_KEY_FILE or SIL_NODE_SSH_KEY" >&2; exit 1
fi
SIL_VAULT_ARGS=()
if [ -n "${ANSIBLE_VAULT_PASSWORD_FILE:-}" ]; then
  cp "$ANSIBLE_VAULT_PASSWORD_FILE" "$SIL_SECRETS/vault_pass"
elif [ -n "${ANSIBLE_VAULT_PASSWORD:-}" ]; then
  printf '%s\n' "$ANSIBLE_VAULT_PASSWORD" > "$SIL_SECRETS/vault_pass"
fi
[ -f "$SIL_SECRETS/vault_pass" ] && SIL_VAULT_ARGS=(--vault-password-file "/workspace/$SIL_SECRETS_REL/vault_pass")
chmod 600 "$SIL_SECRETS"/*

SIL_TARGET="${DEPLOY_HOST_USER}@${DEPLOY_HOST_IP}"
SIL_SSH_OPTS=(-i "$SIL_SECRETS/id_deploy" -o StrictHostKeyChecking=accept-new -o BatchMode=yes)
sil_ssh() { ssh "${SIL_SSH_OPTS[@]}" "$SIL_TARGET" "$@"; }
sil_scp() { scp "${SIL_SSH_OPTS[@]}" "$1" "$SIL_TARGET:$2"; }
sil_ansible() {
  local playbook="$1"; shift
  docker run --rm "${SIL_NET_FLAGS[@]}" \
    -v "$HOST_WORKSPACE:/workspace" -w /workspace \
    -e ANSIBLE_HOST_KEY_CHECKING=False \
    "$ANSIBLE_IMAGE" \
    ansible-playbook -i ansible/inventory.ini "ansible/$playbook" \
      --private-key "/workspace/$SIL_SECRETS_REL/id_deploy" \
      "${SIL_VAULT_ARGS[@]}" -u "$DEPLOY_HOST_USER" "$@"
}
