# shellcheck shell=bash
# Source me: read-only kubectl access to the K3s cluster as the ci-deployer service account
# (infra/k3s/platform.yaml), with the token on disk only for the life of the script (shredded on EXIT).
# MCO-87; since MCO-93 deploys go through Git (gitops.sh) and this account can change nothing.
#
# Env:
#   K3S_DEPLOY_TOKEN  required; from `infra/k3s/setup-cluster.sh token`, a masked CI secret
#   K3S_API_URL       required, for example https://10.0.0.182:6443
#   K3S_CA_FILE       default ci/keys/k3s-server-ca.crt (repo-relative): the pinned cluster CA
#   K3S_NODE_PORT     default 30085 (infra/k3s/platform.yaml)
#   HOST_WORKSPACE, DOCKER_NET_FLAGS   as in sil-access.sh
#   KUBECTL_IMAGE     default: pinned in ci/tool-images.conf
# Gives: k3s_kubectl <args>, k3s_node_urls, k3s_require_ready_nodes, k3s_wait_rollout,
#        k3s_runs_image <image>, k3s_diagnostics
: "${K3S_API_URL:?}"
# shellcheck disable=SC2016  # the literal text "$(" is what Azure leaves for an unset variable
case "${K3S_DEPLOY_TOKEN:-}" in ''|'$('*) echo "K3S_DEPLOY_TOKEN is not set (docs/k3s-deployment.md)" >&2; exit 1 ;; esac
K3S_CA_FILE="${K3S_CA_FILE:-ci/keys/k3s-server-ca.crt}"
[ -s "$K3S_CA_FILE" ] || { echo "Missing pinned cluster CA: $K3S_CA_FILE (docs/k3s-deployment.md)" >&2; exit 1; }
K3S_NODE_PORT="${K3S_NODE_PORT:-30085}"
K3S_NODE_LABEL="mission-control/sensor-gateway=true"
K3S_ROLLOUT_TIMEOUT="${K3S_ROLLOUT_TIMEOUT:-300s}"   # a Pi pulls the image on its first deploy
read -r -a K3S_NET_FLAGS <<< "${DOCKER_NET_FLAGS:---network host}"
# shellcheck source=tool-images.sh
. "$(dirname "${BASH_SOURCE[0]}")/tool-images.sh"   # KUBECTL_IMAGE (pinned)

# Inside the workspace so the kubectl container can mount it; dot-named and removed on exit.
K3S_SECRETS_REL=".k3s-secrets.$$"
k3s_access_cleanup() {
  [ -d "$PWD/$K3S_SECRETS_REL" ] || return 0
  find "$PWD/$K3S_SECRETS_REL" -type f -exec shred -u -z -n 3 {} + 2>/dev/null || true
  rm -rf "${PWD:?}/$K3S_SECRETS_REL"
}
trap k3s_access_cleanup EXIT
( umask 077
  mkdir "$K3S_SECRETS_REL"
  cp "$K3S_CA_FILE" "$K3S_SECRETS_REL/ca.crt"
  # tls-server-name: "kubernetes" is in every K3s API certificate, whatever name or IP the URL uses.
  # The CA is this cluster's own, so no other server can present a certificate that passes.
  cat > "$K3S_SECRETS_REL/config" <<YAML
apiVersion: v1
kind: Config
clusters:
  - name: k3s
    cluster:
      server: "${K3S_API_URL}"
      certificate-authority: ca.crt
      tls-server-name: kubernetes
users:
  - name: ci-deployer
    user:
      token: "${K3S_DEPLOY_TOKEN}"
contexts:
  - name: k3s
    context: {cluster: k3s, user: ci-deployer, namespace: mission-control}
current-context: k3s
YAML
)

k3s_kubectl() {
  docker run --rm -i "${K3S_NET_FLAGS[@]}" \
    --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp:exec,mode=1777 --cap-drop ALL \
    -e HOME=/tmp -e K3S_DATA_DIR=/tmp/k3s -e KUBECONFIG=/k3s/config \
    -v "${HOST_WORKSPACE:-$PWD}/$K3S_SECRETS_REL:/k3s:ro" \
    --entrypoint kubectl "$KUBECTL_IMAGE" "$@"
}

# One URL per labelled node. The Service uses externalTrafficPolicy: Local, so each URL answers only
# for the pod on that node.
k3s_node_urls() {
  local ips ip ips_of_node
  ips="$(k3s_kubectl get nodes -l "$K3S_NODE_LABEL" \
    -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')" || return 1
  [ -n "$ips" ] || { echo "No node has the label $K3S_NODE_LABEL" >&2; return 1; }
  # A node with IPv6 lists several addresses on its line; the Service is IPv4 only, so take that one.
  while read -r ips_of_node; do
    ip="$(grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' <<< "${ips_of_node// /$'\n'}")" \
      || { echo "A labelled node has no IPv4 address: ${ips_of_node}" >&2; return 1; }
    echo "http://${ip}:${K3S_NODE_PORT}"
  done <<< "$ips"
}

# Fails unless every labelled node is Ready: a rollout would otherwise hang on the missing node.
k3s_require_ready_nodes() {
  local nodes name ready bad=0
  nodes="$(k3s_kubectl get nodes -l "$K3S_NODE_LABEL" \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')" || return 1
  [ -n "$nodes" ] || { echo "No node has the label $K3S_NODE_LABEL (infra/k3s/setup-cluster.sh)" >&2; return 1; }
  while read -r name ready; do
    if [ "$ready" = True ]; then echo "--> Node ${name}: Ready"
    else echo "Node ${name} is NotReady" >&2; bad=1; fi
  done <<< "$nodes"
  return "$bad"
}

k3s_wait_rollout() { k3s_kubectl rollout status daemonset/sensor-gateway --timeout="$K3S_ROLLOUT_TIMEOUT"; }

# The finished rollout must be the one that was asked for.
k3s_runs_image() {
  local image
  image="$(k3s_kubectl get daemonset sensor-gateway -o jsonpath='{.spec.template.spec.containers[0].image}')" || return 1
  [ "$image" = "$1" ] || { echo "The cluster runs ${image}, not ${1}" >&2; return 1; }
}

k3s_diagnostics() {
  echo "=== K3S DIAGNOSTICS ===" >&2
  k3s_kubectl get daemonset,pods -o wide >&2 || true
  k3s_kubectl get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 20 >&2 || true
  k3s_kubectl logs -l app.kubernetes.io/name=sensor-gateway --prefix --tail=30 >&2 || true
}
