#!/usr/bin/env bash
# STAGE 5: deploy the release to the labelled K3s nodes through Git (DEPLOY_STRATEGY=K3S, MCO-87, MCO-93).
#   1. every target node must be Ready and Argo CD must be set up, before anything changes
#   2. commit infra/k3s/sensor-gateway.yaml with the verified digest to the deploy branch
#   3. Argo CD applies it; Kyverno checks the image signature again as it enters the cluster
#   4. wait until the new pod is ready on every node; if not, commit the previous state back and fail
# Env: TARGET_RELEASE_TAG, IMAGE_DIGEST (required: there is no deploy by tag here), REGISTRY_HOST,
#      IMAGE_NAME, plus lib/k3s-access.sh env (read-only cluster access) and lib/gitops.sh env (deploy key).
#      Run from the repo root.
# Exit: 0 = running on every node, 1 = not deployed (the previous release keeps running)
set -euo pipefail
[[ "${TARGET_RELEASE_TAG:-}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "TARGET_RELEASE_TAG missing or malformed" >&2; exit 1; }
[[ "${IMAGE_DIGEST:-}" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "IMAGE_DIGEST missing or malformed: refusing to deploy by tag" >&2; exit 1; }
IMAGE="${REGISTRY_HOST:-nexus.homelab.local:8082}/${IMAGE_NAME:-mission-control/sensor-gateway}@${IMAGE_DIGEST}"
# shellcheck source=../lib/k3s-access.sh
. "$(dirname "$0")/../lib/k3s-access.sh"
# shellcheck source=../lib/gitops.sh
. "$(dirname "$0")/../lib/gitops.sh"

echo "=== [STAGE 5] K3S DEPLOY THROUGH GIT ==="
k3s_require_ready_nodes || { echo "Refusing to deploy, nothing was changed. If a node is down, fix it or remove its label to leave it out." >&2; exit 1; }
gitops_require_argocd
gitops_open
sed -e "s|@IMAGE_REF@|${IMAGE}|" -e "s|@RELEASE_TAG@|${TARGET_RELEASE_TAG}|" infra/k3s/sensor-gateway.yaml > "$GITOPS_FILE"
echo "--> Deploying ${IMAGE}"
gitops_publish "Deploy ${TARGET_RELEASE_TAG}"$'\n\n'"Image: ${IMAGE}"$'\n'"$(gitops_source)"

if ! { gitops_wait_sync && k3s_wait_rollout && k3s_runs_image "$IMAGE"; }; then
  echo "Deploy failed: the new release is not running on every node." >&2
  gitops_diagnostics
  k3s_diagnostics
  gitops_rollback "$TARGET_RELEASE_TAG" || echo "CRITICAL: no rollback done; check the cluster." >&2
  exit 1
fi
k3s_kubectl get pods -o wide
echo "SUCCESS: release ${TARGET_RELEASE_TAG} is running on every target node."
