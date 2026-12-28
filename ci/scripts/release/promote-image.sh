#!/usr/bin/env bash
# Promote a vetted image: point the release tags at its DIGEST, only after the gates passed.
# container-build-publish.sh pushes only ":<release>-candidate", so ":<release>" and ":latest"
# never name an image that was not scanned and signed. No rebuild: the tags are added to the
# same manifest list, so the digest (and its cosign signature) stays the same.
#
# Usage: promote-image.sh <registry/repo@sha256:...>
# Env:   TARGET_RELEASE_TAG NEXUS_USER NEXUS_PASS REGISTRY_HOST          required
#        COSIGN_PUBLIC_KEY_PATH   pinned key; the signature is verified before any tag moves
#        ALLOW_UNSIGNED_PROMOTE   true only where there is no signer yet (Jenkins): promotes
#                                 after the scan alone and says so loudly
#        PROMOTE_TAGS             default "<TARGET_RELEASE_TAG> latest"
#        CRANE_IMAGE              default: pinned in ci/tool-images.conf
set -euo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/tool-images.sh
. "$SCRIPTS/lib/tool-images.sh"   # CRANE_IMAGE (pinned)
# shellcheck source=../lib/nexus-ca.sh
. "$SCRIPTS/lib/nexus-ca.sh"   # NEXUS_CACERT, NEXUS_CA_FLAGS
REF="${1:?usage: promote-image.sh <image@sha256:digest>}"
[[ "$REF" == *@sha256:* ]] || { echo "Refusing to promote a tag; pass image@sha256:digest" >&2; exit 2; }
: "${TARGET_RELEASE_TAG:?}" "${NEXUS_USER:?}" "${NEXUS_PASS:?}" "${REGISTRY_HOST:?}" "${CRANE_IMAGE:?}"
ALLOW_UNSIGNED="$(printf %s "${ALLOW_UNSIGNED_PROMOTE:-false}" | tr "[:upper:]" "[:lower:]")"
read -r -a TAGS <<< "${PROMOTE_TAGS:-$TARGET_RELEASE_TAG latest}"

if [ "$ALLOW_UNSIGNED" = "true" ]; then
  echo "WARNING: ALLOW_UNSIGNED_PROMOTE=true: promoting ${REF} after the scan only, WITHOUT a signature." >&2
else
  : "${COSIGN_PUBLIC_KEY_PATH:?missing (or set ALLOW_UNSIGNED_PROMOTE=true where there is no signer)}"
  "$SCRIPTS/verify/verify-image.sh" "$REF" "$COSIGN_PUBLIC_KEY_PATH"   # exits non-zero: no tag moves
fi

# One throwaway container. The password goes in by name (-e NEXUS_PASS) and stdin, never on a
# command line.
export NEXUS_USER NEXUS_PASS REGISTRY_HOST REF
docker run --rm --network host -e NEXUS_USER -e NEXUS_PASS -e REGISTRY_HOST -e REF "${NEXUS_CA_FLAGS[@]}" \
  --entrypoint sh "$CRANE_IMAGE" -c '
    set -eu
    printf "%s" "$NEXUS_PASS" | crane auth login "$REGISTRY_HOST" -u "$NEXUS_USER" --password-stdin >/dev/null 2>&1 \
      || { echo "Registry login to $REGISTRY_HOST failed" >&2; exit 1; }   # quiet: hides the plaintext-config warning
    for tag in "$@"; do
      crane tag "$REF" "$tag"
      echo "--> Promoted ${REF%@*}:${tag} -> ${REF#*@}"
    done' sh "${TAGS[@]}"
