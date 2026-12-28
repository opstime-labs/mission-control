#!/usr/bin/env bash
# Local test of the K3s deploy path (MCO-87, MCO-93) on a throwaway cluster: one K3s server, two agents, a
# password-protected HTTPS registry (its own CA, as Nexus since MCO-95) and a Git server, all in Docker, with the real Argo CD and Kyverno.
# Nothing outside Docker is changed.
#   ci/tests/k3s-deploy-test.sh          about 8 minutes; needs git, ssh and a Docker that allows --privileged
# Proves: setup-cluster.sh, setup-gitops.sh, deploy and update through Git, a release without a signature, one
# that never starts, one that fails after the deploy (verify-and-recover.sh exit 2), a change by hand, a bad
# commit on the deploy branch, a signature in cosign's new format only, a node that is down, Kyverno down, and the limits of the CI account.
# Not covered: prepare-node.sh (systemd), arm64, ZAP (a stub answers for it), GitHub itself.
# Env: HUB_MIRROR   prefix for Docker Hub images, for example "mirror.gcr.io/" (default: none)
#      K3S_AIRGAP_IMAGES   K3s airgap image archive, for a host without direct internet access (optional)
#      GITOPS_IMAGES   `docker save` archive with the Argo CD, Kyverno and redis images, for a host that cannot
#                      reach their registries; their digests are then not checked (optional)
#      SERVICE_IMAGE   a local build of the real service, deployed as the last release (optional)
#      KEEP=1       leave the cluster running afterwards
set -euo pipefail
cd "$(dirname "$0")/../.."
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
refused() {   # refused <what> <text the error must contain> <command...>
  local what="$1" reason="$2"; shift 2
  if "$@" >"$WORK/out" 2>&1; then fail "$what was allowed"; fi
  grep -qi -- "$reason" "$WORK/out" || { cat "$WORK/out"; fail "$what: refused for another reason than '$reason'"; }
  pass "$what is refused"
}

# shellcheck source=../scripts/lib/tool-images.sh
. ci/scripts/lib/tool-images.sh
export KUBECTL_IMAGE="${HUB_MIRROR:-}${KUBECTL_IMAGE}"
BUSYBOX="${HUB_MIRROR:-}library/busybox:1.37"
P="mck3s$$"; WORK="$(mktemp -d)"
export DOCKER_CONFIG="$WORK/docker"   # the test logs in to its own registry only
cleanup() {
  [ "${KEEP:-}" = 1 ] && { echo "Kept: containers $P-*, files in $WORK"; return; }
  docker rm -fv "$P-server" "$P-a1" "$P-a2" "$P-reg" "$P-git" >/dev/null 2>&1 || true
  docker network rm "$P" >/dev/null 2>&1 || true
  docker rmi -f "$P-zap" "$P-git" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "=== Node addresses"
# A Pi with IPv6 has two internal addresses, and kubectl prints both on one line (GitLab #163).
# shellcheck disable=SC2329  # called by k3s-access.sh in place of the real docker
node_urls() (
  docker() { printf '10.0.0.163 2607:fea8::1979\n2607:fea8::2 10.0.0.164\n'; }
  export K3S_API_URL=https://unused K3S_DEPLOY_TOKEN=unused K3S_CA_FILE=ci/keys/k3s-server-ca.crt
  . ci/scripts/lib/k3s-access.sh; k3s_node_urls
)
[ "$(node_urls | paste -sd' ')" = "http://10.0.0.163:30085 http://10.0.0.164:30085" ] || { node_urls; fail "node URLs"; }
pass "a node with an IPv4 and an IPv6 address gives one valid URL"

echo "=== Registry and test releases"
docker network create "$P" >/dev/null
# User "ci", password "lab-test": only for this registry, which lives as long as the test.
# shellcheck disable=SC2016  # a bcrypt hash, not variables
echo 'ci:$2b$05$qll7IlGkN7R7a5XvUtzK9eg0r5ZoTAQzO4SBWLW/r1SuurBlcpt2y' > "$WORK/htpasswd"
# A throwaway CA and a certificate for the name of the lab's Nexus; 127.0.0.1 is how this host reaches it.
mkdir -m 700 "$WORK/tls"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=k3s-deploy-test CA" \
  -keyout "$WORK/tls/ca.key" -out "$WORK/tls/ca.crt" 2>/dev/null
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=nexus.homelab.local" \
  -CA "$WORK/tls/ca.crt" -CAkey "$WORK/tls/ca.key" -addext basicConstraints=critical,CA:FALSE \
  -addext "subjectAltName=DNS:nexus.homelab.local,IP:127.0.0.1" -keyout "$WORK/tls/server.key" -out "$WORK/tls/server.crt" 2>/dev/null
docker run -d --name "$P-reg" --network "$P" --network-alias nexus.homelab.local -p 127.0.0.1::8082 \
  -e REGISTRY_HTTP_ADDR=:8082 -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=test \
  -e REGISTRY_AUTH_HTPASSWD_PATH=/htpasswd -v "$WORK/htpasswd:/htpasswd:ro" \
  -e REGISTRY_HTTP_TLS_CERTIFICATE=/tls/server.crt -e REGISTRY_HTTP_TLS_KEY=/tls/server.key -v "$WORK/tls:/tls:ro" \
  "${HUB_MIRROR:-}library/registry:3" >/dev/null
REG="$(docker port "$P-reg" 8082 | head -n1)"
for _ in {1..20}; do docker login -u ci --password-stdin "$REG" <<< lab-test >/dev/null 2>&1 && break; sleep 0.5; done
push() { docker push "$1" | grep -oE 'sha256:[a-f0-9]{64} size' | cut -d' ' -f1; }   # prints the digest
release() {   # release <name> <start command> -> pushes a small image, prints its digest
  mkdir -p "$WORK/$1/www"; echo ok > "$WORK/$1/www/health"; echo "$1" > "$WORK/$1/www/version"
  printf 'FROM %s\nCOPY www /www\nUSER 1654:1654\nCMD ["sh","-c","%s"]\n' "$BUSYBOX" "$2" > "$WORK/$1/Dockerfile"
  docker build -q -t "$REG/mission-control/sensor-gateway:$1" "$WORK/$1" >/dev/null
  push "$REG/mission-control/sensor-gateway:$1"
}
# A throwaway key; otherwise signed like ci/scripts/sign/sign-image.sh does it, with the pinned cosign.
mkdir -m 700 "$WORK/sign"; cp -R "$DOCKER_CONFIG" "$WORK/sign/docker"
cosign() { docker run --rm --network host -u "$(id -u):$(id -g)" -e COSIGN_PASSWORD= -e DOCKER_CONFIG=/work/docker -v "$WORK/sign:/work" -w /work \
  -v "$WORK/tls/ca.crt:/nexus-ca/ca.crt:ro" -e SSL_CERT_DIR=/etc/ssl/certs:/nexus-ca "$COSIGN_IMAGE" "$@" >"$WORK/out" 2>&1 || { cat "$WORK/out"; fail "cosign $1"; }; }
cosign generate-key-pair
cosign signing-config create --out signing-config.json
sign_new() { cosign sign --yes --key cosign.key --signing-config signing-config.json "$REG/mission-control/sensor-gateway@$1"; }
sign() {
  sign_new "$1"
  cosign sign --yes --key cosign.key --new-bundle-format=false --use-signing-config=false --tlog-upload=false "$REG/mission-control/sensor-gateway@$1"
}
V1="$(release v1 'exec httpd -f -p 8080 -h /www')"
V2="$(release v2 'exec httpd -f -p 8080 -h /www')"
CRASH="$(release crash 'echo cannot start; exit 1')"
# Healthy at first, then dead for good: only the probe after the deploy can catch it.
LATE="$(release late '[ -f /tmp/dead ] && sleep 9999; httpd -p 8080 -h /www; sleep 50; touch /tmp/dead')"
UNSIGNED="$(release unsigned 'exec httpd -f -p 8080 -h /www')"
NEWFORMAT="$(release newformat 'exec httpd -f -p 8080 -h /www; true')"
for d in "$V1" "$V2" "$CRASH" "$LATE"; do sign "$d"; done; sign_new "$NEWFORMAT"
mkdir "$WORK/zap"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "covered /health" > /zap/wrk/zap-coverage.txt\n' > "$WORK/zap/zap-api-scan.py"
printf 'FROM %s\nCOPY --chmod=755 zap-api-scan.py /bin/\n' "$BUSYBOX" > "$WORK/zap/Dockerfile"
docker build -q -t "$P-zap" "$WORK/zap" >/dev/null

echo "=== Git server"
ssh-keygen -q -t ed25519 -N '' -f "$WORK/deploy_key"; ssh-keygen -q -t ed25519 -N '' -f "$WORK/host_key"
mkdir "$WORK/git"; cp "$WORK/deploy_key.pub" "$WORK/host_key" "$WORK/git/"
cat > "$WORK/git/Dockerfile" <<EOF
FROM ${HUB_MIRROR:-}alpine/git:latest
COPY --chmod=600 host_key /etc/ssh/host_key
COPY --chmod=644 deploy_key.pub /etc/ssh/authorized_keys
RUN adduser -D -s /usr/bin/git-shell git && echo git:x | chpasswd && mkdir -p /run/sshd && git init -q --bare /srv/mc.git && chown -R git /srv/mc.git
ENTRYPOINT ["/usr/sbin/sshd","-D","-e","-h","/etc/ssh/host_key","-o","AuthorizedKeysFile=/etc/ssh/authorized_keys","-o","PasswordAuthentication=no"]
EOF
docker build -q -t "$P-git" "$WORK/git" >/dev/null
docker run -d --name "$P-git" --network "$P" "$P-git" >/dev/null

echo "=== Cluster"
# The same two files that infra/k3s/prepare-node.sh writes on a real node.
printf 'mirrors:\n  "nexus.homelab.local:8082":\n    endpoint:\n      - "https://nexus.homelab.local:8082"\nconfigs:\n  "nexus.homelab.local:8082":\n    tls:\n      ca_file: /etc/rancher/k3s/homelab-ca.crt\n' > "$WORK/registries.yaml"
# Lets the cluster also run where Docker itself has no CAP_SYS_RESOURCE (some cloud sandboxes).
printf "version = 3\n[plugins.'io.containerd.cri.v1.runtime']\n  restrict_oom_score_adj = true\n" > "$WORK/containerd.toml"
NODE_OPTS=(-d --privileged --network "$P" --tmpfs /run --tmpfs /var/run -e K3S_TOKEN=throwaway
           -v "$WORK/registries.yaml:/etc/rancher/k3s/registries.yaml:ro"
           -v "$WORK/tls/ca.crt:/etc/rancher/k3s/homelab-ca.crt:ro"
           -v "$WORK/containerd.toml:/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/test.toml:ro")
[ -n "${K3S_AIRGAP_IMAGES:-}" ] && NODE_OPTS+=(-v "$K3S_AIRGAP_IMAGES:/var/lib/rancher/k3s/agent/images/airgap.tar.zst:ro")
KUBELET=()
[ "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs ] || KUBELET=(--kubelet-arg=fail-cgroupv1=false)
docker run "${NODE_OPTS[@]}" --name "$P-server" --hostname server -v "$PWD/infra/k3s:/infra:ro" "$KUBECTL_IMAGE" \
  server --disable traefik,metrics-server,local-storage,servicelb \
  --kube-controller-manager-arg=node-monitor-grace-period=16s "${KUBELET[@]}" >/dev/null
for a in a1 a2; do
  docker run "${NODE_OPTS[@]}" --name "$P-$a" --hostname "$a" -e "K3S_URL=https://$P-server:6443" "$KUBECTL_IMAGE" agent "${KUBELET[@]}" >/dev/null
done
admin() { docker exec -i -w /infra "$P-server" kubectl "$@"; }
wait_nodes() { for _ in {1..90}; do [ "$(admin get nodes 2>/dev/null | grep -cw Ready)" = 3 ] && return; sleep 1; done; admin get nodes; fail "cluster not ready"; }
wait_nodes
ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-$1"; }
mkdir "$WORK/bin"   # the setup scripts call "kubectl": give them the cluster's own, with the admin login
mkdir "$WORK/k3s"; docker cp -qL "$P-server:/bin/kubectl" "$WORK/k3s/kubectl"
docker exec "$P-server" cat /etc/rancher/k3s/k3s.yaml | sed "s|https://127.0.0.1:6443|https://$(ip server):6443|" > "$WORK/admin.yaml"
printf '#!/bin/sh\nK3S_DATA_DIR=%s KUBECONFIG=%s exec %s "$@"\n' "$WORK/k3s" "$WORK/admin.yaml" "$WORK/k3s/kubectl" > "$WORK/bin/kubectl"; chmod +x "$WORK/bin/kubectl"
setup() { PATH="$WORK/bin:$PATH" infra/k3s/setup-cluster.sh "$@"; }
gitops() {
  PATH="$WORK/bin:$PATH" GITOPS_DIR="$WORK/gitops" COSIGN_PUBLIC_KEY="$WORK/sign/cosign.pub" NEXUS_IP="$(ip reg)" \
    NEXUS_CACERT="$WORK/tls/ca.crt" NEXUS_ADDRESS="$REG" infra/k3s/setup-gitops.sh "$@"
}
NEXUS_USER=ci NEXUS_PASS=lab-test setup apply a1 a2
setup ca > "$WORK/ca.crt"
K3S_DEPLOY_TOKEN="$(setup token)"
K3S_API_URL="https://$(ip server):6443"
export K3S_DEPLOY_TOKEN K3S_API_URL K3S_CA_FILE="$WORK/ca.crt" ZAP_IMAGE="$P-zap" DAST_REPORT_DIR=dast-reports DEPLOY_STRATEGY=K3S K3S_ROLLOUT_TIMEOUT=120s
deploy() { TARGET_RELEASE_TAG="$1" IMAGE_DIGEST="$2" ci/scripts/deploy/deploy-k3s.sh >"$WORK/out" 2>&1; }
serves() {   # both nodes answer with this release
  local n
  for n in a1 a2; do [ "$(curl -s --retry 5 --max-time 3 "http://$(ip $n):30085/version")" = "$1" ] || { cat "$WORK/out"; fail "$n does not serve $1"; }; done
}
pass "setup-cluster.sh: namespace, policies, pull secret, labels, token"
if TARGET_RELEASE_TAG=v1 IMAGE_DIGEST="$V1" GITOPS_DEPLOY_KEY=dW51c2Vk ci/scripts/deploy/deploy-k3s.sh >"$WORK/out" 2>&1; then fail "a deploy without Argo CD passed"; fi
grep -q 'no Argo CD application' "$WORK/out" || { cat "$WORK/out"; fail "a deploy without Argo CD: wrong reason"; }
pass "a deploy before setup-gitops.sh is refused"

# The homelab already runs a release that CI applied itself, before MCO-93. Argo CD has to take it over.
sed -e "s|@IMAGE_REF@|nexus.homelab.local:8082/mission-control/sensor-gateway@$V1|" -e 's|@RELEASE_TAG@|old|' infra/k3s/sensor-gateway.yaml | admin apply -f - >/dev/null
UID_BEFORE="$(admin -n mission-control get daemonset sensor-gateway -o jsonpath='{.metadata.uid}')"

echo "=== Argo CD and Kyverno"
# The real manifests, with this test's Git server instead of GitHub, and a shorter wait between two looks at it.
GIT_URL="ssh://git@$(ip git)/srv/mc.git"
cp -R infra/k3s/gitops "$WORK/gitops"
sed -i "s|https://github.com/opstime-labs/mission-control.git|$GIT_URL|" "$WORK/gitops/application.yaml"
sed -i 's|timeout.reconciliation: 60s|timeout.reconciliation: 10s|' "$WORK/gitops/argocd/kustomization.yaml"
if [ -n "${GITOPS_IMAGES:-}" ]; then
  for n in server a1 a2; do docker exec -i "$P-$n" ctr -n k8s.io images import - < "$GITOPS_IMAGES" >/dev/null 2>&1 & done; wait
  sed -i -E 's/^( *)digest: .*/\1newTag: "@&"/' "$WORK"/gitops/*/kustomization.yaml   # tags instead of digests
  sed -i -E '/public.ecr.aws/,/newTag/ s/newTag: .*/newTag: 8.10.1-alpine/' "$WORK/gitops/argocd/kustomization.yaml"
  sed -i -E 's/newTag: .*/newTag: v1.20.0/' "$WORK/gitops/kyverno/kustomization.yaml"
  # Use the loaded images: the upstream manifest asks the registry every time.
  { printf '  - target: {kind: "Deployment|StatefulSet"}\n    patch: |\n      - {op: add, path: /spec/template/spec/containers/0/imagePullPolicy, value: IfNotPresent}\n'
    printf '  - target: {kind: Deployment, name: "argocd-(redis|repo-server)"}\n    patch: |\n      - {op: add, path: /spec/template/spec/initContainers/0/imagePullPolicy, value: IfNotPresent}\n'
  } >> "$WORK/gitops/argocd/patches"
  sed -i "/^patches:/r $WORK/gitops/argocd/patches" "$WORK/gitops/argocd/kustomization.yaml"
fi
gitops apply >"$WORK/out" 2>&1 || { cat "$WORK/out"; admin get pods -A; fail "setup-gitops.sh apply"; }
# GitHub is public and needs no login; this Git server does.
admin -n argocd create secret generic repo --from-literal=type=git --from-literal=url="$GIT_URL" --from-literal=insecure=true \
  --from-literal=sshPrivateKey="$(cat "$WORK/deploy_key")" >/dev/null
admin -n argocd label secret repo argocd.argoproj.io/secret-type=repository >/dev/null
gitops apply >"$WORK/out" 2>&1 || { cat "$WORK/out"; fail "setup-gitops.sh apply, second run"; }
printf '%s %s\n' "$(ip git)" "$(cut -d' ' -f1,2 "$WORK/host_key.pub")" > "$WORK/known_hosts"
GITOPS_DEPLOY_KEY="$(base64 -w0 "$WORK/deploy_key")"
export GITOPS_DEPLOY_KEY GITOPS_REPO="$GIT_URL" GITOPS_KNOWN_HOSTS="$WORK/known_hosts" GITOPS_SYNC_TIMEOUT=120
pass "setup-gitops.sh: both installed on the control plane, and a second run changes nothing"

echo "=== Deploys"
refused "a deploy without a digest" "refusing to deploy by tag" deploy v1 ""
refused "a Git server with another host key" "Host key verification failed" \
  env GITOPS_KNOWN_HOSTS=<(printf '%s %s\n' "$(ip git)" "$(cut -d' ' -f1,2 "$WORK/deploy_key.pub")") \
  TARGET_RELEASE_TAG=v1 IMAGE_DIGEST="$V1" ci/scripts/deploy/deploy-k3s.sh
deploy v1 "$V1" || { cat "$WORK/out"; fail "first deploy"; }; serves v1; pass "first deploy: v1 on both nodes, pulled with the secret"
[ "$UID_BEFORE" = "$(admin -n mission-control get daemonset sensor-gateway -o jsonpath='{.metadata.uid}')" ] || fail "the old workload was replaced, not taken over"
pass "Argo CD took over the workload that was already running"
gitops check || fail "setup-gitops.sh check"
ci/scripts/deploy/verify-and-recover.sh >"$WORK/out" 2>&1 || { cat "$WORK/out"; fail "verify of a healthy release"; }
pass "verify-and-recover.sh: healthy release passes"
deploy v2 "$V2" || { cat "$WORK/out"; fail "update"; }; serves v2; pass "update: v2 on both nodes"
PODS="$(admin -n mission-control get pods -o name | sort)"
refused "a release without a signature" "no valid signature" deploy unsigned "$UNSIGNED"
grep -q 'Rolling back to "v2"' "$WORK/out" || { cat "$WORK/out"; fail "the branch still holds the unsigned release"; }
[ "$PODS" = "$(admin -n mission-control get pods -o name | sort)" ] || fail "the unsigned release touched the running pods"
serves v2; pass "the pods of v2 were not touched by it"
if K3S_ROLLOUT_TIMEOUT=20s deploy crash "$CRASH"; then fail "a release that never starts passed"; fi
serves v2; pass "a release that never starts fails the deploy; v2 keeps serving"
deploy late "$LATE" || { cat "$WORK/out"; fail "deploy of the late failure"; }
for _ in {1..90}; do curl -sf --max-time 1 "http://$(ip a1):30085/health" >/dev/null || break; sleep 1; done
rc=0; TARGET_RELEASE_TAG=late ci/scripts/deploy/verify-and-recover.sh >"$WORK/out" 2>&1 || rc=$?
[ "$rc" = 2 ] || { cat "$WORK/out"; fail "verify-and-recover.sh exit $rc, expected 2"; }
serves v2; pass "a release that dies after the deploy is rolled back to v2, not to the failed one (exit 2)"

echo "=== A node that is down"
docker pause "$P-a2" >/dev/null
for _ in {1..60}; do [[ "$(admin get node a2)" == *NotReady* ]] && break; sleep 1; done
refused "a deploy while a2 is down" "a2 is NotReady" deploy v1 "$V1"
docker unpause "$P-a2" >/dev/null; wait_nodes; serves v2; pass "nothing changed on the healthy node"

echo "=== Limits"
as_ci() { admin -n mission-control --token="$K3S_DEPLOY_TOKEN" --server=https://127.0.0.1:6443 --kubeconfig=/dev/null --insecure-skip-tls-verify "$@"; }
as_ci get daemonset sensor-gateway >/dev/null || fail "the CI account cannot read its own workload"
refused "CI account: reading secrets" forbidden as_ci get secrets
refused "CI account: creating a pod" forbidden as_ci run x --image=x
refused "CI account: deleting the workload" forbidden as_ci delete daemonset sensor-gateway
refused "CI account: another namespace" forbidden as_ci -n kube-system get pods
refused "CI account: changing the network policy" forbidden as_ci patch networkpolicy sensor-gateway -p '{"spec":{"egress":[{}]}}'
refused "CI account: changing the workload" forbidden as_ci patch daemonset sensor-gateway -p '{"spec":{"minReadySeconds":1}}'
refused "CI account: changing the Argo CD application" forbidden as_ci -n argocd patch application mission-control --type merge -p '{"spec":{"project":"default"}}'
refused "CI account: reading Argo CD secrets" forbidden as_ci -n argocd get secrets
patch_image() { admin -n mission-control patch --dry-run=server daemonset sensor-gateway -p "{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"sensor-gateway\",\"image\":\"$1\"}]}}}}"; }
refused "an image by tag" "pinned by digest" patch_image nexus.homelab.local:8082/mission-control/sensor-gateway:v1
refused "an image from another registry" "pinned by digest" patch_image "docker.io/library/busybox@${V1}"
patch_image "nexus.homelab.local:8082/mission-control/sensor-gateway@$NEWFORMAT" >"$WORK/out" 2>&1 || { cat "$WORK/out"; fail "an image signed only in cosign's new format"; }
pass "Kyverno accepts an image signed only in cosign's new format"
refused "a privileged pod, even for the admin" PodSecurity admin -n mission-control run x \
  --image="nexus.homelab.local:8082/mission-control/sensor-gateway@${V1}" --privileged
POD="$(admin -n mission-control get pods -o jsonpath='{.items[0].metadata.name}')"
refused "writing to the pod's root filesystem" "read-only file system" admin -n mission-control exec "$POD" -- touch /x
connect() { admin -n mission-control exec "$POD" -- nc -w 3 -z "$(ip reg)" 8082 >/dev/null 2>&1; }
connect && fail "the pod can open connections"
admin -n mission-control delete networkpolicy sensor-gateway >/dev/null; sleep 5
connect || fail "control: the pod cannot connect without the policy either"
admin apply -f platform.yaml >/dev/null; pass "the network policy, and nothing else, stops outgoing connections"
if [ -n "${SERVICE_IMAGE:-}" ]; then
  docker tag "$SERVICE_IMAGE" "$REG/mission-control/sensor-gateway:real"
  REAL="$(push "$REG/mission-control/sensor-gateway:real")"
  sign "$REAL"
  deploy real "$REAL" \
    || { cat "$WORK/out"; fail "deploy of the real service"; }
  for n in a1 a2; do curl -sf --retry 5 --max-time 3 "http://$(ip $n):30085/api/sensors/telemetry" || fail "$n: no telemetry"; echo; done
  pass "the real service runs with a read-only root filesystem and no capabilities"
fi

echo "=== Argo CD guards the cluster"
admin -n mission-control patch daemonset sensor-gateway -p '{"spec":{"template":{"spec":{"terminationGracePeriodSeconds":99}}}}' >/dev/null
for _ in {1..60}; do [ "$(admin -n mission-control get daemonset sensor-gateway -o jsonpath='{.spec.template.spec.terminationGracePeriodSeconds}')" = 15 ] && break; sleep 1; done
[ "$(admin -n mission-control get daemonset sensor-gateway -o jsonpath='{.spec.template.spec.terminationGracePeriodSeconds}')" = 15 ] || fail "a change by hand stayed"
pass "a change made by hand is put back"
# What a stolen deploy key can do: push anything to the branch. Argo CD must still refuse everything but the workload.
( export GIT_CONFIG_GLOBAL=/dev/null GIT_SSH_COMMAND="ssh -i $WORK/deploy_key -o UserKnownHostsFile=$WORK/known_hosts"
  git clone -q -b gitops/homelab "$GIT_URL" "$WORK/evil"; cd "$WORK/evil"
  printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: sensor-gateway, namespace: mission-control}\nspec: {podSelector: {}, egress: [{}]}\n' > homelab/open.yaml
  sed 's/namespace: mission-control/namespace: kube-system/' homelab/sensor-gateway.yaml > homelab/elsewhere.yaml
  git add . && git -c user.name=x -c user.email=x@x commit -qm evil && git push -q origin HEAD )
for _ in {1..60}; do MSG="$(admin -n argocd get application mission-control -o jsonpath='{.status.conditions[*].message}')"; [[ "$MSG" == *"is not managed"* ]] && break; sleep 1; done
[[ "$MSG" == *'"kube-system" for DaemonSet "sensor-gateway" is not managed'* && "$MSG" == *"NetworkPolicy sensor-gateway is excluded"* ]] || { echo "$MSG"; fail "Argo CD did not refuse the bad commit"; }
connect && fail "the network policy was replaced from the branch"
[ -z "$(admin -n kube-system get daemonset -o name)" ] || fail "a workload was created in kube-system"
pass "a commit that opens the network policy and deploys to kube-system changes nothing"
deploy v2 "$V2" || { cat "$WORK/out"; fail "deploy after a bad commit"; }; serves v2; pass "the next deploy cleans the branch"
# Gone and not coming back, as after a crash. Not "scale to 0": Kyverno then removes its own webhooks.
admin cordon server >/dev/null
admin -n kyverno delete pod --all --wait --timeout=60s >/dev/null
refused "a new pod while Kyverno is down" "failed calling webhook" patch_image "nexus.homelab.local:8082/mission-control/sensor-gateway@${V1}"
curl -sf --retry 3 --max-time 3 "http://$(ip a1):30085/health" >/dev/null || fail "the running release stopped with Kyverno"
admin -n default create configmap other-namespace --dry-run=server --from-literal=a=b >/dev/null || fail "Kyverno down blocks other namespaces"
pass "Kyverno down: the running release and other namespaces are not affected"
admin uncordon server >/dev/null

setup revoke >/dev/null; sleep 12   # the API server caches a valid token for about 10 seconds
refused "a deploy with a revoked token" "must be logged in" deploy v1 "$V1"
if compgen -G '.k3s-secrets.*' >/dev/null; then fail "token left on disk"; else pass "no token left in the workspace"; fi
echo "ALL CHECKS PASSED"
