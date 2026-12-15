# shellcheck shell=bash
# Source me: export the pinned tool images from ci/tool-images.conf. A variable already set in
# the environment wins, so a CI tool can override one image without editing the file.
_tool_images_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tool-images.conf"
while IFS='=' read -r _k _v; do
  case "$_k" in ''|\#*) continue ;; esac
  [ -n "${!_k:-}" ] || export "$_k=$_v"
done < "$_tool_images_file"
unset _k _v _tool_images_file
