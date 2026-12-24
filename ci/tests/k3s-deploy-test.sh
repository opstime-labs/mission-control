#!/usr/bin/env bash
# Local test of the K3s deploy path (MCO-87) on a throwaway cluster: one K3s server, two agents and a
# password-protected plain-HTTP registry, all in Docker. Nothing outside Docker is changed.
#   ci/tests/k3s-deploy-test.sh          about 5 minutes; needs a Docker that allows --privileged
# Proves: setup-cluster.sh, deploy, update, a release that never starts, a release that fails after the
# deploy (verify-and-recover.sh exit 2), a node that is down, and the limits of the CI account.
# Not covered: prepare-node.sh (systemd), arm64, ZAP (a stub answers for it).
# Env: HUB_MIRROR   prefix for Docker Hub images, for example "mirror.gcr.io/" (default: none)
#      K3S_AIRGAP_IMAGES   K3s airgap image archive, for a host without direct internet access (optional)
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
  docker rm -fv "$P-server" "$P-a1" "$P-a2" "$P-reg" >/dev/null 2>&1 || true
  docker network rm "$P" >/dev/null 2>&1 || true
  docker rmi -f "$P-zap" >/dev/null 2>&1 || true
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
docker run -d --name "$P-reg" --network "$P" --network-alias nexus.homelab.local -p 127.0.0.1::8082 \
  -e REGISTRY_HTTP_ADDR=:8082 -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=test \
  -e REGISTRY_AUTH_HTPASSWD_PATH=/htpasswd -v "$WORK/htpasswd:/htpasswd:ro" "${HUB_MIRROR:-}library/registry:3" >/dev/null
REG="$(docker port "$P-reg" 8082 | head -n1)"
for _ in {1..20}; do docker login -u ci --password-stdin "$REG" <<< lab-test >/dev/null 2>&1 && break; sleep 0.5; done
release() {   # release <name> <start command> -> pushes a small image, prints its digest
  mkdir -p "$WORK/$1/www"; echo ok > "$WORK/$1/www/health"; echo "$1" > "$WORK/$1/www/version"
  printf 'FROM %s\nCOPY www /www\nUSER 1654:1654\nCMD ["sh","-c","%s"]\n' "$BUSYBOX" "$2" > "$WORK/$1/Dockerfile"
  docker build -q -t "$REG/mission-control/sensor-gateway:$1" "$WORK/$1" >/dev/null
  docker push -q "$REG/mission-control/sensor-gateway:$1" >/dev/null
  docker buildx imagetools inspect "$REG/mission-control/sensor-gateway:$1" --format '{{.Manifest.Digest}}'
}
V1="$(release v1 'exec httpd -f -p 8080 -h /www')"
V2="$(release v2 'exec httpd -f -p 8080 -h /www')"
CRASH="$(release crash 'echo cannot start; exit 1')"
# Healthy at first, then dead for good: only the probe after the deploy can catch it.
LATE="$(release late '[ -f /tmp/dead ] && sleep 9999; httpd -p 8080 -h /www; sleep 50; touch /tmp/dead')"
mkdir "$WORK/zap"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "covered /health" > /zap/wrk/zap-coverage.txt\n' > "$WORK/zap/zap-api-scan.py"
printf 'FROM %s\nCOPY --chmod=755 zap-api-scan.py /bin/\n' "$BUSYBOX" > "$WORK/zap/Dockerfile"
docker build -q -t "$P-zap" "$WORK/zap" >/dev/null

echo "=== Cluster"
printf 'mirrors:\n  "nexus.homelab.local:8082":\n    endpoint:\n      - "http://nexus.homelab.local:8082"\n' > "$WORK/registries.yaml"
# Lets the cluster also run where Docker itself has no CAP_SYS_RESOURCE (some cloud sandboxes).
printf "version = 3\n[plugins.'io.containerd.cri.v1.runtime']\n  restrict_oom_score_adj = true\n" > "$WORK/containerd.toml"
NODE_OPTS=(-d --privileged --network "$P" --tmpfs /run --tmpfs /var/run -e K3S_TOKEN=throwaway
           -v "$WORK/registries.yaml:/etc/rancher/k3s/registries.yaml:ro"
           -v "$WORK/containerd.toml:/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/test.toml:ro")
[ -n "${K3S_AIRGAP_IMAGES:-}" ] && NODE_OPTS+=(-v "$K3S_AIRGAP_IMAGES:/var/lib/rancher/k3s/agent/images/airgap.tar.zst:ro")
KUBELET=()
[ "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs ] || KUBELET=(--kubelet-arg=fail-cgroupv1=false)
docker run "${NODE_OPTS[@]}" --name "$P-server" --hostname server -v "$PWD/infra/k3s:/infra:ro" "$KUBECTL_IMAGE" \
  server --disable traefik,metrics-server,local-storage,coredns,servicelb \
  --kube-controller-manager-arg=node-monitor-grace-period=16s "${KUBELET[@]}" >/dev/null
for a in a1 a2; do
  docker run "${NODE_OPTS[@]}" --name "$P-$a" --hostname "$a" -e "K3S_URL=https://$P-server:6443" "$KUBECTL_IMAGE" agent "${KUBELET[@]}" >/dev/null
done
admin() { docker exec -i -w /infra "$P-server" kubectl "$@"; }
wait_nodes() { for _ in {1..90}; do [ "$(admin get nodes 2>/dev/null | grep -cw Ready)" = 3 ] && return; sleep 1; done; admin get nodes; fail "cluster not ready"; }
wait_nodes
mkdir "$WORK/bin"   # setup-cluster.sh calls "kubectl": give it the admin one
printf '#!/bin/sh\nexec docker exec -i -w /infra %s kubectl "$@"\n' "$P-server" > "$WORK/bin/kubectl"; chmod +x "$WORK/bin/kubectl"
setup() { PATH="$WORK/bin:$PATH" infra/k3s/setup-cluster.sh "$@"; }
NEXUS_USER=ci NEXUS_PASS=lab-test setup apply a1 a2
setup ca > "$WORK/ca.crt"
K3S_DEPLOY_TOKEN="$(setup token)"
ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-$1"; }
K3S_API_URL="https://$(ip server):6443"
export K3S_DEPLOY_TOKEN K3S_API_URL K3S_CA_FILE="$WORK/ca.crt" ZAP_IMAGE="$P-zap" DAST_REPORT_DIR=dast-reports DEPLOY_STRATEGY=K3S K3S_ROLLOUT_TIMEOUT=120s
deploy() { TARGET_RELEASE_TAG="$1" IMAGE_DIGEST="$2" ci/scripts/deploy/deploy-k3s.sh >"$WORK/out" 2>&1; }
serves() {   # both nodes answer with this release
  local n
  for n in a1 a2; do [ "$(curl -s --retry 5 --max-time 3 "http://$(ip $n):30085/version")" = "$1" ] || { cat "$WORK/out"; fail "$n does not serve $1"; }; done
}
pass "setup-cluster.sh: namespace, policies, pull secret, labels, token"

echo "=== Deploys"
refused "a deploy without a digest" "refusing to deploy by tag" deploy v1 ""
deploy v1 "$V1" || { cat "$WORK/out"; fail "first deploy"; }; serves v1; pass "first deploy: v1 on both nodes, pulled with the secret"
ci/scripts/deploy/verify-and-recover.sh >"$WORK/out" 2>&1 || { cat "$WORK/out"; fail "verify of a healthy release"; }
pass "verify-and-recover.sh: healthy release passes"
deploy v2 "$V2" || { cat "$WORK/out"; fail "update"; }; serves v2; pass "update: v2 on both nodes"
if K3S_ROLLOUT_TIMEOUT=20s deploy crash "$CRASH"; then fail "a release that never starts passed"; fi
serves v2; pass "a release that never starts fails the deploy; v2 keeps serving"
deploy late "$LATE" || { cat "$WORK/out"; fail "deploy of the late failure"; }
for _ in {1..90}; do curl -sf --max-time 1 "http://$(ip a1):30085/health" >/dev/null || break; sleep 1; done
rc=0; ci/scripts/deploy/verify-and-recover.sh >"$WORK/out" 2>&1 || rc=$?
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
patch_image() { as_ci patch daemonset sensor-gateway -p "{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"sensor-gateway\",\"image\":\"$1\"}]}}}}"; }
refused "an image by tag" "pinned by digest" patch_image nexus.homelab.local:8082/mission-control/sensor-gateway:v1
refused "an image from another registry" "pinned by digest" patch_image "docker.io/library/busybox@${V1}"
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
  docker push -q "$REG/mission-control/sensor-gateway:real" >/dev/null
  deploy real "$(docker buildx imagetools inspect "$REG/mission-control/sensor-gateway:real" --format '{{.Manifest.Digest}}')" \
    || { cat "$WORK/out"; fail "deploy of the real service"; }
  for n in a1 a2; do curl -sf --retry 5 --max-time 3 "http://$(ip $n):30085/api/sensors/telemetry" || fail "$n: no telemetry"; echo; done
  pass "the real service runs with a read-only root filesystem and no capabilities"
fi
setup revoke >/dev/null; sleep 12   # the API server caches a valid token for about 10 seconds
refused "a deploy with a revoked token" "must be logged in" deploy v1 "$V1"
if compgen -G '.k3s-secrets.*' >/dev/null; then fail "token left on disk"; else pass "no token left in the workspace"; fi
echo "ALL CHECKS PASSED"
