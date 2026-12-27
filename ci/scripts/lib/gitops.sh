# shellcheck shell=bash
# Source me after k3s-access.sh: deploy through Git (MCO-93). CI commits the wanted state to a branch, and
# Argo CD in the cluster applies it. CI has no write access to the cluster.
#
# Env:
#   GITOPS_DEPLOY_KEY   required; SSH deploy key with write access to the repository (PEM text or base64 of it)
#   GITOPS_REPO         default git@github.com:opstime-labs/mission-control.git
#   GITOPS_BRANCH       default gitops/homelab (infra/k3s/gitops/application.yaml names the same branch)
#   GITOPS_KNOWN_HOSTS  default ci/keys/github_known_hosts: the pinned host key of the Git server
#   GITOPS_SYNC_TIMEOUT default 300 (seconds) until Argo CD has applied a commit; it looks every 60 seconds
# Gives: gitops_require_argocd, gitops_open, gitops_publish <message>, gitops_wait_sync, gitops_rollback <tag>,
#        gitops_diagnostics; GITOPS_FILE = the manifest to write before gitops_publish
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
case "${GITOPS_DEPLOY_KEY:-}" in ''|'$('*) echo "GITOPS_DEPLOY_KEY is not set (docs/k3s-deployment.md)" >&2; exit 1 ;; esac
GITOPS_REPO="${GITOPS_REPO:-git@github.com:opstime-labs/mission-control.git}"
GITOPS_BRANCH="${GITOPS_BRANCH:-gitops/homelab}"
GITOPS_KNOWN_HOSTS="$(realpath "${GITOPS_KNOWN_HOSTS:-ci/keys/github_known_hosts}")"
GITOPS_SYNC_TIMEOUT="${GITOPS_SYNC_TIMEOUT:-300}"

# Outside the workspace: nothing here is mounted into a container or can end up in an artifact.
GITOPS_TMP="$(mktemp -d)"
gitops_cleanup() { shred -u -z "$GITOPS_TMP/key" 2>/dev/null || true; rm -rf "$GITOPS_TMP"; }
trap 'gitops_cleanup; k3s_access_cleanup' EXIT
GITOPS_FILE="$GITOPS_TMP/repo/homelab/sensor-gateway.yaml"
GITOPS_SHA=""
( umask 077
  case "$GITOPS_DEPLOY_KEY" in
    *"-----BEGIN"*) printf '%s\n' "$GITOPS_DEPLOY_KEY" > "$GITOPS_TMP/key" ;;
    *)              printf '%s' "$GITOPS_DEPLOY_KEY" | base64 -d > "$GITOPS_TMP/key" ;;
  esac
)

gitops_git() {   # git in the deploy branch, without the runner's own settings, hooks and credentials
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0 \
  GIT_SSH_COMMAND="ssh -F /dev/null -i $GITOPS_TMP/key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$GITOPS_KNOWN_HOSTS" \
  git -C "$GITOPS_TMP/repo" -c user.name=mission-control-ci -c user.email=ci@homelab.local "$@"
}

# Argo CD must be there before anything is committed.
gitops_require_argocd() {
  k3s_kubectl -n argocd get application mission-control -o name >/dev/null \
    || { echo "The cluster has no Argo CD application 'mission-control' (infra/k3s/setup-gitops.sh apply)" >&2; return 1; }
}

gitops_open() {
  local heads
  mkdir "$GITOPS_TMP/repo" && gitops_git init -q -b "$GITOPS_BRANCH" && gitops_git remote add origin "$GITOPS_REPO" || return 1
  heads="$(gitops_git ls-remote origin "refs/heads/$GITOPS_BRANCH")" || { echo "Cannot read $GITOPS_REPO with the deploy key" >&2; return 1; }
  if [ -n "$heads" ]; then   # two commits: the running state, and the one to roll back to
    gitops_git fetch -q --depth 2 origin "$GITOPS_BRANCH" && gitops_git reset -q --hard FETCH_HEAD || return 1
    GITOPS_SHA="$(gitops_git rev-parse HEAD)"
  else
    echo "--> ${GITOPS_BRANCH} does not exist yet: first deploy through Git"
  fi
  mkdir -p "$(dirname "$GITOPS_FILE")"
}

# Commits GITOPS_FILE and pushes. No force: if another pipeline deployed in the meantime, this one fails.
# The commit is the whole state: any other file somebody put next to the manifest is removed.
gitops_publish() {
  find "$(dirname "$GITOPS_FILE")" -mindepth 1 ! -path "$GITOPS_FILE" -delete && gitops_git add -A homelab || return 1
  if [ -n "$GITOPS_SHA" ] && gitops_git diff --cached --quiet; then
    echo "--> The branch already holds this state (${GITOPS_SHA:0:12})"; return 0
  fi
  gitops_git commit -q -m "$1" || return 1
  gitops_git push -q origin "HEAD:refs/heads/$GITOPS_BRANCH" \
    || { echo "Push to $GITOPS_BRANCH refused: another deploy came first, or the key has no write access. Nothing was deployed." >&2; return 1; }
  GITOPS_SHA="$(gitops_git rev-parse HEAD)"
  echo "--> Committed ${GITOPS_SHA:0:12} to ${GITOPS_BRANCH}"
}

gitops_app() { k3s_kubectl -n argocd get application mission-control -o jsonpath="$1"; }

# Waits until Argo CD has applied GITOPS_SHA. Fails at once when the cluster refuses it.
gitops_wait_sync() {
  local sync revision phase tried deadline=$((SECONDS + GITOPS_SYNC_TIMEOUT))
  echo "--> Waiting for Argo CD to apply ${GITOPS_SHA:0:12}"
  while [ "$SECONDS" -lt "$deadline" ]; do
    IFS='|' read -r sync revision phase tried < <(gitops_app '{.status.sync.status}|{.status.sync.revision}|{.status.operationState.phase}|{.status.operationState.operation.sync.revision}{"\n"}') || true
    if [ "$sync" = Synced ] && [ "$revision" = "$GITOPS_SHA" ]; then echo "--> Argo CD: Synced"; return 0; fi
    if [ "$tried" = "$GITOPS_SHA" ] && [[ "$phase" =~ ^(Failed|Error)$ ]]; then
      echo "Argo CD could not apply the release:" >&2
      gitops_app '{.status.operationState.message}{"\n"}' >&2 || true
      return 1
    fi
    sleep 5
  done
  echo "Argo CD did not apply the commit in ${GITOPS_SYNC_TIMEOUT} seconds." >&2
  return 1
}

# Back to the state before the deploy of <tag>, as a new commit: the history shows both. A rollback restores
# the older content, so the parent of a deploy is always what ran before it, never an earlier failure.
gitops_rollback() {
  if ! grep -qF "mission-control/release: \"$1\"" "$GITOPS_FILE" 2>/dev/null; then
    echo "$GITOPS_BRANCH does not hold release $1 any more: not rolling back somebody else's deploy." >&2; return 1
  fi
  gitops_git show HEAD~1:homelab/sensor-gateway.yaml > "$GITOPS_TMP/previous" 2>/dev/null \
    || { echo "No earlier release to roll back to." >&2; return 1; }
  cp "$GITOPS_TMP/previous" "$GITOPS_FILE"
  echo "--> Rolling back to $(sed -n 's|^ *mission-control/release: ||p' "$GITOPS_FILE" | head -n1)"
  gitops_publish "Roll back $1"$'\n\n'"$(gitops_source)" && gitops_wait_sync && k3s_wait_rollout
}

# Which pipeline did it: the link of the CI job, whatever the tool.
gitops_source() {
  if [ -n "${CI_JOB_URL:-}" ]; then echo "Pipeline: $CI_JOB_URL"
  elif [ -n "${GITHUB_RUN_ID:-}" ]; then echo "Pipeline: $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
  elif [ -n "${BUILD_BUILDID:-}" ]; then echo "Pipeline: Azure DevOps build $BUILD_BUILDID"
  else echo "Pipeline: none (run by hand)"; fi
}

gitops_diagnostics() {
  echo "=== ARGO CD ===" >&2
  gitops_app 'sync: {.status.sync.status} at {.status.sync.revision}{"\n"}health: {.status.health.status}{"\n"}last sync: {.status.operationState.phase} {.status.operationState.message}{"\n"}{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' >&2 || true
}
