#!/usr/bin/env bash
# Argo CD and Kyverno for the K3s deploy target (MCO-93). Run by an admin on the control-plane node, with
# an admin kubeconfig, after `setup-cluster.sh apply`. Safe to run again. Never run by CI.
#
#   setup-gitops.sh apply      install both (control plane only), let Kyverno check image signatures, let
#                              Argo CD deploy the branch gitops/homelab, and take the CI account's write access away
#   setup-gitops.sh check      prove it: the signed image that runs is accepted, an unsigned one from the
#                              same repository is refused (dry run, nothing changes)
#   setup-gitops.sh password   first password of the Argo CD user "admin"
# Env: NEXUS_IP (default: what nexus.homelab.local resolves to on this host; pods need it too)
#      COSIGN_PUBLIC_KEY (default ci/keys/cosign.pub), GITOPS_DIR (default ./gitops), WAIT (default 300s)
#      NEXUS_CACERT (default ci/keys/homelab-ca.crt: who signed the certificate of Nexus)
#      NEXUS_ADDRESS (host:port for "check", default nexus.homelab.local:8082)
set -euo pipefail
cd "$(dirname "$0")"
NS=mission-control
REGISTRY=nexus.homelab.local:8082
REPOSITORY=mission-control/sensor-gateway
GITOPS_DIR="${GITOPS_DIR:-gitops}"
COSIGN_PUBLIC_KEY="${COSIGN_PUBLIC_KEY:-../../ci/keys/cosign.pub}"
NEXUS_CACERT="${NEXUS_CACERT:-../../ci/keys/homelab-ca.crt}"
WAIT="${WAIT:-300s}"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
apply() { kubectl apply --server-side --force-conflicts -f - >/dev/null; }

nexus_ip() {
  local ip="${NEXUS_IP:-}"
  [ -n "$ip" ] || ip="$(getent ahostsv4 "${REGISTRY%:*}" | awk 'NR==1{print $1}')" || true
  # 127.x is this host's own name for itself; inside a pod it means the pod.
  case "$ip" in ''|127.*) echo "Set NEXUS_IP to the LAN address of ${REGISTRY%:*} and run this again." >&2; return 1 ;; esac
  echo "$ip"
}

case "${1:-}" in
  apply)
    kubectl -n "$NS" get secret nexus-pull >/dev/null || { echo "Run setup-cluster.sh apply <node>... first." >&2; exit 1; }
    [ -s "$COSIGN_PUBLIC_KEY" ] || { echo "Missing public key: $COSIGN_PUBLIC_KEY" >&2; exit 1; }
    [ -s "$NEXUS_CACERT" ] || { echo "Missing CA certificate: $NEXUS_CACERT" >&2; exit 1; }
    IP="$(nexus_ip)"

    echo "--> Download the pinned Argo CD and Kyverno manifests"
    cp -R "$GITOPS_DIR/." "$WORK/"
    while read -r sum url; do
      case "$url" in *kyverno*) to="$WORK/kyverno/${url##*/}" ;; *) to="$WORK/argocd/${url##*/}" ;; esac
      curl -fsSL --retry 3 -o "$to" "$url"
      echo "$sum  $to" | sha256sum -c --quiet - || { echo "Refusing $url: not the file that was reviewed." >&2; exit 1; }
    done < "$GITOPS_DIR/sources.sha256"

    echo "--> Let pods find ${REGISTRY%:*} (${IP})"
    # K3s' CoreDNS loads extra zones from this ConfigMap. Other keys in it are left alone.
    ZONE="$(printf '%s:53 {\n  hosts {\n    %s %s\n  }\n}\n' "${REGISTRY%:*}" "$IP" "${REGISTRY%:*}")"
    if [ "$(kubectl -n kube-system get configmap coredns-custom --ignore-not-found -o jsonpath='{.data.mission-control\.server}')" != "$ZONE" ]; then
      kubectl create configmap coredns-custom -n kube-system --from-literal=mission-control.server="$ZONE" --dry-run=client -o yaml | apply
      kubectl -n kube-system rollout restart deployment/coredns
      kubectl -n kube-system rollout status deployment/coredns --timeout="$WAIT"
    fi

    echo "--> Kyverno"
    cp "$NEXUS_CACERT" "$WORK/kyverno/homelab-ca.crt"   # becomes a ConfigMap that Kyverno mounts
    kubectl kustomize "$WORK/kyverno" | apply
    # Kyverno reads signatures from Nexus with the same read-only login as the nodes.
    kubectl -n "$NS" get secret nexus-pull -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
      | kubectl -n kyverno create secret generic nexus-pull --type=kubernetes.io/dockerconfigjson \
          --from-file=.dockerconfigjson=/dev/stdin --dry-run=client -o yaml | apply
    kubectl -n kyverno rollout status deployment/kyverno-admission-controller --timeout="$WAIT"
    awk 'NR==FNR { key[++n]=$0; next }
         /@COSIGN_PUBLIC_KEY@/ { sub(/@.*/, ""); for (i=1; i<=n; i++) print $0 key[i]; next } { print }' \
      "$COSIGN_PUBLIC_KEY" "$WORK/image-signature-policy.yaml" | apply
    kubectl wait imagevalidatingpolicy/mission-control-image-signature --timeout="$WAIT" \
      --for=jsonpath='{.status.conditionStatus.ready}'=true

    echo "--> Argo CD"
    kubectl kustomize "$WORK/argocd" | apply
    apply < "$WORK/access.yaml"
    kubectl -n argocd rollout status deployment/argocd-repo-server --timeout="$WAIT"
    kubectl -n argocd rollout status deployment/argocd-server --timeout="$WAIT"
    kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout="$WAIT"
    apply < "$WORK/application.yaml"

    kubectl apply -f platform.yaml >/dev/null   # the CI account is read-only from here on
    echo "Done. Next: setup-gitops.sh check"
    ;;
  check)
    IMAGE="$(kubectl -n "$NS" get daemonset sensor-gateway -o jsonpath='{.spec.template.spec.containers[0].image}')"
    AUTH="$(kubectl -n "$NS" get secret nexus-pull -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
      | sed -n 's/.*"auth":"\([^"]*\)".*/\1/p')"
    # The release signature is on the image index. Each platform's own manifest is a real image in the
    # same repository without a signature of its own: the right test for "unsigned".
    CHILD="$(printf 'header = "Authorization: Basic %s"\n' "$AUTH" \
      | curl -fsS --cacert "$NEXUS_CACERT" -K - -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
          "https://${NEXUS_ADDRESS:-$REGISTRY}/v2/$REPOSITORY/manifests/${IMAGE#*@}" \
      | grep -oE 'sha256:[a-f0-9]{64}' | head -n1)" || { echo "Cannot read $IMAGE from Nexus." >&2; exit 1; }
    pod() {   # pod <digest> -> asks the API server to admit a pod, without creating it
      kubectl create --dry-run=server -f - <<YAML 2>&1
apiVersion: v1
kind: Pod
metadata: {name: signature-check, namespace: $NS}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1654, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: check
      image: $REGISTRY/$REPOSITORY@$1
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
    }
    OUT="$(pod "${IMAGE#*@}")" || { echo "$OUT"; echo "CHECK FAILED: the signed image is refused." >&2; exit 1; }
    echo "PASS  signed image ${IMAGE#*@}: accepted"
    if OUT="$(pod "$CHILD")"; then echo "CHECK FAILED: an unsigned image is accepted." >&2; exit 1; fi
    grep -q 'no valid signature' <<< "$OUT" || { echo "$OUT"; echo "CHECK FAILED: refused for another reason." >&2; exit 1; }
    echo "PASS  unsigned image ${CHILD}: refused by Kyverno"
    kubectl -n argocd get application mission-control
    echo "CHECK PASSED"
    ;;
  password) kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo ;;
  *) echo "usage: setup-gitops.sh apply | check | password" >&2; exit 64 ;;
esac
