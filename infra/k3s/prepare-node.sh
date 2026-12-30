#!/usr/bin/env bash
# Node side of the K3s deploy target (MCO-87). Run on each Raspberry Pi that should run the gateway:
#   sudo ./prepare-node.sh
# 1. checks what K3s needs   2. gives containerd the CA of the lab's Nexus registry (HTTPS, MCO-95)
# 3. lets K3s remove images unused for a week (MCO-102)   4. (re)starts k3s-agent, enables it at boot
# It does not touch Docker, the blue/green containers or /opt/mission-control.
set -euo pipefail
[ "$EUID" -eq 0 ] || { echo "Run with sudo." >&2; exit 1; }
REGISTRY=nexus.homelab.local:8082
FILE=/etc/rancher/k3s/registries.yaml
CA=/etc/rancher/k3s/homelab-ca.crt
CA_SOURCE="$(dirname "$0")/../../ci/keys/homelab-ca.crt"
[ -s "$CA_SOURCE" ] || { echo "$CA_SOURCE is missing: run this from a checkout of the repository." >&2; exit 1; }

systemctl cat k3s-agent >/dev/null 2>&1 || { echo "k3s-agent is not installed on this node." >&2; exit 1; }
getent hosts "${REGISTRY%:*}" >/dev/null || { echo "${REGISTRY%:*} does not resolve: add it to /etc/hosts." >&2; exit 1; }
# Raspberry Pi OS can start with the memory controller off; the kubelet then refuses to start.
if [ -f /sys/fs/cgroup/cgroup.controllers ] && ! grep -qw memory /sys/fs/cgroup/cgroup.controllers; then
  echo "The memory cgroup is off. Add 'cgroup_memory=1 cgroup_enable=memory' to the one line in" >&2
  echo "/boot/firmware/cmdline.txt, reboot, and run this again." >&2; exit 1
fi

MIRROR='mirrors:\n  "%s":\n    endpoint:\n      - "%s://%s"\n'
# shellcheck disable=SC2059  # the format is the constant above
OLD="$(printf "$MIRROR" "$REGISTRY" http "$REGISTRY")"   # what this script wrote before Nexus had TLS
# shellcheck disable=SC2059
WANT="$(printf "$MIRROR" "$REGISTRY" https "$REGISTRY"; printf 'configs:\n  "%s":\n    tls:\n      ca_file: %s\n' "$REGISTRY" "$CA")"
if [ -f "$FILE" ] && [ "$(cat "$FILE")" != "$WANT" ] && [ "$(cat "$FILE")" != "$OLD" ]; then
  echo "$FILE already has other content. Add this to it by hand, then run: systemctl restart k3s-agent" >&2
  echo "$WANT" >&2; exit 1
fi
install -d -m 755 "$(dirname "$FILE")"
install -m 644 "$CA_SOURCE" "$CA"
printf '%s\n' "$WANT" > "$FILE"
# Image cleanup. By default K3s removes unused images only when the disk is 85% full; now also after a week.
# The week starts again when K3s restarts.
AGENT_DIR=/var/lib/rancher/k3s/agent
install -d -m 755 "$AGENT_DIR/etc/kubelet.conf.d" "$AGENT_DIR/images"
cat > "$AGENT_DIR/etc/kubelet.conf.d/50-image-gc.conf" <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageMaximumGCAge: 168h
EOF
# Every new pod needs the pause image, but the cleanup sees it as unused. K3s never removes images named in
# a .txt file here. The version depends on K3s: run this script again after a K3s upgrade.
PAUSE="$(k3s agent --help | sed -n 's/.*--pause-image.*default: "\([^"]*\)".*/\1/p')"
[ -n "$PAUSE" ] || { echo "Could not read the name of the pause image from 'k3s agent --help'." >&2; exit 1; }
echo "docker.io/$PAUSE" > "$AGENT_DIR/images/pause.txt"
systemctl enable k3s-agent
systemctl restart k3s-agent
echo "Done. On the control plane, 'kubectl get nodes' should show this node as Ready within a minute."
