#!/usr/bin/env bash
# Cluster side of the K3s deploy target (MCO-87). Run by an admin on the control-plane node, with an
# admin kubeconfig. Safe to run again.
#
#   setup-cluster.sh apply <node>...   create namespace, RBAC, network and image policy, the Nexus pull
#                                      secret (asks for a user and password), and label the nodes
#   setup-cluster.sh ca                print the cluster CA (public) for ci/keys/k3s-server-ca.crt
#   setup-cluster.sh token             print a new CI token, valid for 90 days: store it as the masked CI
#                                      secret K3S_DEPLOY_TOKEN, and nowhere else
#   setup-cluster.sh revoke            make every CI token issued so far invalid
# Env: NEXUS_USER, NEXUS_PASS (optional; asked for when unset), TOKEN_DURATION (default 2160h)
set -euo pipefail
cd "$(dirname "$0")"
NS=mission-control
REGISTRY=nexus.homelab.local:8082
case "${1:-}" in
  apply)
    shift
    [ $# -gt 0 ] || { echo "Name the nodes that should run the gateway, for example: apply rpi-400" >&2; exit 64; }
    kubectl get node "$@" >/dev/null   # stop on a typing error before changing anything
    [ -n "${NEXUS_USER:-}" ] || read -r -p "Nexus user (read-only is enough): " NEXUS_USER
    [ -n "${NEXUS_PASS:-}" ] || { read -r -s -p "Nexus password: " NEXUS_PASS; echo; }
    kubectl apply -f platform.yaml
    # The password goes through stdin, so it never shows up in the process list.
    AUTH="$(printf '%s:%s' "$NEXUS_USER" "$NEXUS_PASS" | base64 -w0)"
    printf '{"auths":{"%s":{"auth":"%s"}}}' "$REGISTRY" "$AUTH" \
      | kubectl -n "$NS" create secret generic nexus-pull --type=kubernetes.io/dockerconfigjson \
          --from-file=.dockerconfigjson=/dev/stdin --dry-run=client -o yaml \
      | kubectl apply -f -
    kubectl label node "$@" mission-control/sensor-gateway=true --overwrite
    kubectl get nodes -L mission-control/sensor-gateway
    ;;
  ca)     kubectl -n "$NS" get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' ;;
  token)  kubectl -n "$NS" create token ci-deployer --duration="${TOKEN_DURATION:-2160h}" ;;
  revoke) kubectl -n "$NS" delete serviceaccount ci-deployer && kubectl apply -f platform.yaml ;;
  *) echo "usage: setup-cluster.sh apply <node>... | ca | token | revoke" >&2; exit 64 ;;
esac
