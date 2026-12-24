#!/usr/bin/env bash
# STAGE 5: deploy the release to the labelled K3s nodes (DEPLOY_STRATEGY=K3S, MCO-87).
#   1. every target node must be Ready, before anything changes
#   2. apply infra/k3s/sensor-gateway.yaml with the verified digest
#   3. wait until the new pod is ready on every node; if not, roll back and fail
# Env: TARGET_RELEASE_TAG, IMAGE_DIGEST (required: there is no deploy by tag here), REGISTRY_HOST,
#      IMAGE_NAME, plus lib/k3s-access.sh env. Run from the repo root.
# Exit: 0 = running on every node, 1 = not deployed (the previous release keeps running)
set -euo pipefail
[[ "${TARGET_RELEASE_TAG:-}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "TARGET_RELEASE_TAG missing or malformed" >&2; exit 1; }
[[ "${IMAGE_DIGEST:-}" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "IMAGE_DIGEST missing or malformed: refusing to deploy by tag" >&2; exit 1; }
IMAGE="${REGISTRY_HOST:-nexus.homelab.local:8082}/${IMAGE_NAME:-mission-control/sensor-gateway}@${IMAGE_DIGEST}"
# shellcheck source=../lib/k3s-access.sh
. "$(dirname "$0")/../lib/k3s-access.sh"

echo "=== [STAGE 5] K3S ROLLING DEPLOY ==="
k3s_require_ready_nodes || { echo "Refusing to deploy, nothing was changed. If a node is down, fix it or remove its label to leave it out." >&2; exit 1; }

BEFORE="$(k3s_revision)"
echo "--> Running revision: ${BEFORE} (0 = first deploy). Deploying ${IMAGE}"
sed -e "s|@IMAGE_REF@|${IMAGE}|" -e "s|@RELEASE_TAG@|${TARGET_RELEASE_TAG}|" \
    -e "s|@ROLLBACK_REVISION@|${BEFORE}|" infra/k3s/sensor-gateway.yaml | k3s_kubectl apply -f -

if ! k3s_wait_rollout; then
  echo "Rollout failed: the new release did not become ready on every node." >&2
  k3s_diagnostics
  k3s_rollback || echo "CRITICAL: no rollback done; check the cluster." >&2
  exit 1
fi
k3s_kubectl get pods -o wide
echo "SUCCESS: release ${TARGET_RELEASE_TAG} is running on every target node."
