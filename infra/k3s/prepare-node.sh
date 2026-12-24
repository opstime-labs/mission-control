#!/usr/bin/env bash
# Node side of the K3s deploy target (MCO-87). Run on each Raspberry Pi that should run the gateway:
#   sudo ./prepare-node.sh
# 1. checks what K3s needs   2. tells containerd that the lab's Nexus registry speaks plain HTTP
# 3. (re)starts k3s-agent and enables it at boot
# It does not touch Docker, the blue/green containers or /opt/mission-control.
set -euo pipefail
[ "$EUID" -eq 0 ] || { echo "Run with sudo." >&2; exit 1; }
REGISTRY=nexus.homelab.local:8082
FILE=/etc/rancher/k3s/registries.yaml

systemctl cat k3s-agent >/dev/null 2>&1 || { echo "k3s-agent is not installed on this node." >&2; exit 1; }
getent hosts "${REGISTRY%:*}" >/dev/null || { echo "${REGISTRY%:*} does not resolve: add it to /etc/hosts." >&2; exit 1; }
# Raspberry Pi OS can start with the memory controller off; the kubelet then refuses to start.
if [ -f /sys/fs/cgroup/cgroup.controllers ] && ! grep -qw memory /sys/fs/cgroup/cgroup.controllers; then
  echo "The memory cgroup is off. Add 'cgroup_memory=1 cgroup_enable=memory' to the one line in" >&2
  echo "/boot/firmware/cmdline.txt, reboot, and run this again." >&2; exit 1
fi

WANT="$(printf 'mirrors:\n  "%s":\n    endpoint:\n      - "http://%s"\n' "$REGISTRY" "$REGISTRY")"
if [ -f "$FILE" ] && [ "$(cat "$FILE")" != "$WANT" ]; then
  echo "$FILE already has other content. Add this to it by hand, then run: systemctl restart k3s-agent" >&2
  echo "$WANT" >&2; exit 1
fi
install -d -m 755 "$(dirname "$FILE")"
printf '%s\n' "$WANT" > "$FILE"
systemctl enable k3s-agent
systemctl restart k3s-agent
echo "Done. On the control plane, 'kubectl get nodes' should show this node as Ready within a minute."
