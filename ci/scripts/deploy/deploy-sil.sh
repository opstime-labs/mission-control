#!/usr/bin/env bash
# STAGE 5: deploy the release to the SIL node.
#   deploy-sil.sh ansible    blue/green cutover via ansible/deploy.yml (default)
#   deploy-sil.sh ssh        standalone fallback: copy infra/scripts/deploy.sh and run it
# Env: TARGET_RELEASE_TAG, IMAGE_DIGEST (optional, ansible only), plus lib/sil-access.sh env.
set -euo pipefail
: "${TARGET_RELEASE_TAG:?}"
STRATEGY="${1:-ansible}"
# shellcheck source=../lib/sil-access.sh
. "$(dirname "$0")/../lib/sil-access.sh"

case "$STRATEGY" in
  ansible)
    echo "=== [STAGE 5] ANSIBLE BLUE/GREEN CUTOVER ON SIL TARGET ==="
    echo "--> Baseline active slot: [$(sil_ssh "cat /opt/mission-control/active_slot 2>/dev/null || echo blue")]"
    EXTRA=(-e "target_tag=${TARGET_RELEASE_TAG}")
    [ -n "${IMAGE_DIGEST:-}" ] && EXTRA+=(-e "image_digest=${IMAGE_DIGEST}")
    sil_ansible deploy.yml "${EXTRA[@]}"
    ;;
  ssh)
    echo "=== [STAGE 5] STANDALONE SSH CUTOVER ==="
    sil_ssh "mkdir -p /tmp/mission-control"
    sil_scp infra/scripts/deploy.sh /tmp/mission-control/deploy.sh
    sil_ssh "chmod 750 /tmp/mission-control/deploy.sh && /tmp/mission-control/deploy.sh '${TARGET_RELEASE_TAG}'"
    sil_ssh "rm -rf /tmp/mission-control"
    ;;
  *) echo "usage: deploy-sil.sh [ansible|ssh]" >&2; exit 64 ;;
esac
