#!/usr/bin/env bash
# Local test of the container health dashboard (MCO-89) on a throwaway K3s node with a small Prometheus,
# and the real Grafana with the data source and dashboard from infra/metrics. Nothing outside Docker changes.
#   ci/tests/container-health-test.sh      about 3 minutes; needs a Docker that allows --privileged
# Proves: setup-monitoring.sh, the limits of both accounts, and the answer of every dashboard query for
# a healthy pod, a crashing pod, a pod killed for memory and a pod without limits.
# Not covered: the real Prometheus (Helm chart), which this one copies two scrape jobs from, and arm64.
# Env: HUB_MIRROR   prefix for Docker Hub images, for example "mirror.gcr.io/" (default: none)
#      KSM_REPOSITORY   where to get kube-state-metrics (default registry.k8s.io/kube-state-metrics)
#      K3S_AIRGAP_IMAGES   K3s airgap image archive, for a host without direct internet access (optional)
#      KEEP=1       leave everything running afterwards
set -euo pipefail
cd "$(dirname "$0")/../.."
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
# shellcheck source=../scripts/lib/tool-images.sh
. ci/scripts/lib/tool-images.sh
K3S_IMAGE="${HUB_MIRROR:-}${KUBECTL_IMAGE}"
GRAFANA_IMAGE="${HUB_MIRROR:-}$(sed -n 's/^ *image: \(grafana.*\)$/\1/p' infra/metrics/compose.yml)"
PROM_IMAGE=prom/prometheus:v3.9.1
P="mchealth$$"; WORK="$(mktemp -d)"; chmod 755 "$WORK"
cleanup() {
  [ "${KEEP:-}" = 1 ] && { echo "Kept: containers $P-*, files in $WORK"; return; }
  docker rm -fv "$P-server" "$P-reg" "$P-grafana" >/dev/null 2>&1 || true
  docker network rm "$P" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "=== Images and cluster"
docker network create "$P" >/dev/null
docker run -d --name "$P-reg" --network "$P" -p 127.0.0.1::5000 "${HUB_MIRROR:-}library/registry:3" >/dev/null
REG="$(docker port "$P-reg" 5000 | head -n1)"
for _ in {1..40}; do curl -sf --noproxy '*' "http://$REG/v2/" >/dev/null && break; sleep 0.25; done
KSM="$(sed -n 's/^ *image: registry.k8s.io\/kube-state-metrics\/\(.*\)$/\1/p' infra/k3s/monitoring.yaml)"
KSM_NAME="${KSM%%:*}"; KSM_DIGEST="${KSM##*@}"
copy() { docker buildx imagetools create -t "$REG/$2" "$1" >"$WORK/copy.log" 2>&1 || { cat "$WORK/copy.log"; fail "copy of $1"; }; }
copy "${KSM_REPOSITORY:-registry.k8s.io/kube-state-metrics}/$KSM_NAME@$KSM_DIGEST" "kube-state-metrics/${KSM%%@*}" &
copy "${HUB_MIRROR:-docker.io/}$PROM_IMAGE" "$PROM_IMAGE" &
copy "${HUB_MIRROR:-docker.io/}library/busybox:1.37" library/busybox:1.37 &
wait %1 && wait %2 && wait %3
printf 'mirrors:\n  registry.k8s.io: {endpoint: ["http://%s:5000"]}\n  docker.io: {endpoint: ["http://%s:5000"]}\n' "$P-reg" "$P-reg" > "$WORK/registries.yaml"
# Lets the cluster also run where Docker itself has no CAP_SYS_RESOURCE (some cloud sandboxes).
printf "version = 3\n[plugins.'io.containerd.cri.v1.runtime']\n  restrict_oom_score_adj = true\n" > "$WORK/containerd.toml"
OPTS=(); [ -n "${K3S_AIRGAP_IMAGES:-}" ] && OPTS+=(-v "$K3S_AIRGAP_IMAGES:/var/lib/rancher/k3s/agent/images/airgap.tar.zst:ro")
KUBELET=(); [ "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs ] || KUBELET=(--kubelet-arg=fail-cgroupv1=false)
docker run -d --privileged --network "$P" --tmpfs /run --tmpfs /var/run --name "$P-server" --hostname server \
  -v "$WORK/registries.yaml:/etc/rancher/k3s/registries.yaml:ro" -v "$PWD/infra/k3s:/infra:ro" \
  -v "$WORK/containerd.toml:/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/test.toml:ro" "${OPTS[@]}" "$K3S_IMAGE" \
  server --disable traefik,metrics-server,local-storage,coredns,servicelb "${KUBELET[@]}" >/dev/null
admin() { docker exec -i -w /infra "$P-server" kubectl "$@"; }
for _ in {1..90}; do [[ "$(admin get nodes 2>/dev/null)" == *" Ready "* ]] && break; sleep 1; done

echo "=== Prometheus as the Helm chart sets it up, and four pods to look at"
admin apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: monitoring}
---
apiVersion: v1
kind: Namespace
metadata: {name: demo}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: default, namespace: demo}   # otherwise created a moment too late for the pods below
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus-server, namespace: monitoring}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: prometheus-server}
rules:
  - {apiGroups: [""], resources: [nodes, nodes/metrics, services, pods], verbs: [get, list, watch]}
  - {apiGroups: [discovery.k8s.io], resources: [endpointslices], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: prometheus-server}
subjects: [{kind: ServiceAccount, name: prometheus-server, namespace: monitoring}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: prometheus-server}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: prometheus-server, namespace: monitoring}
data:
  prometheus.yml: |
    global: {scrape_interval: 5s}
    scrape_configs:
      - job_name: kubernetes-nodes-cadvisor
        scheme: https
        tls_config: {ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt, insecure_skip_verify: true}
        bearer_token_file: /var/run/secrets/kubernetes.io/serviceaccount/token
        metrics_path: /metrics/cadvisor
        kubernetes_sd_configs: [{role: node}]
        relabel_configs: [{action: labelmap, regex: __meta_kubernetes_node_label_(.+)}]
      - job_name: kubernetes-service-endpoints
        honor_labels: true
        kubernetes_sd_configs: [{role: endpointslice}]
        relabel_configs:
          - {source_labels: [__meta_kubernetes_service_annotation_prometheus_io_scrape], action: keep, regex: true}
          - {source_labels: [__address__, __meta_kubernetes_service_annotation_prometheus_io_port], action: replace, target_label: __address__, regex: '(.+?)(?::\d+)?;(\d+)', replacement: '\$1:\$2'}
          - {action: labelmap, regex: __meta_kubernetes_service_label_(.+)}
          - {source_labels: [__meta_kubernetes_namespace], action: replace, target_label: namespace}
          - {source_labels: [__meta_kubernetes_service_name], action: replace, target_label: service}
          - {source_labels: [__meta_kubernetes_pod_node_name], action: replace, target_label: node}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: prometheus-server, namespace: monitoring}
spec:
  selector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  template:
    metadata: {labels: {app.kubernetes.io/name: prometheus}}
    spec:
      serviceAccountName: prometheus-server
      containers:
        - name: prometheus-server
          image: $PROM_IMAGE
          args: [--config.file=/etc/config/prometheus.yml, --storage.tsdb.path=/data, --web.enable-lifecycle]
          volumeMounts: [{name: config, mountPath: /etc/config}, {name: data, mountPath: /data}]
      volumes: [{name: config, configMap: {name: prometheus-server}}, {name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: prometheus-server, namespace: monitoring}
spec:
  selector: {app.kubernetes.io/name: prometheus}
  ports: [{name: http, port: 80, targetPort: 9090}]
$(pod() { printf -- '---\napiVersion: v1\nkind: Pod\nmetadata: {name: %s, namespace: demo}\nspec:\n  terminationGracePeriodSeconds: 0\n  containers:\n    - name: main\n      image: busybox:1.37\n      command: [sh, -c, "%s"]\n      resources: {%s}\n' "$@"; }
  pod busy 'while :; do :; done' 'limits: {cpu: 100m, memory: 32Mi}'
  pod crashing 'exit 1' 'limits: {cpu: 100m, memory: 32Mi}'
  pod greedy 'tail /dev/zero' 'limits: {cpu: 500m, memory: 32Mi}'
  pod unlimited 'sleep 9999' '')
YAML

echo "=== Setup"
mkdir "$WORK/bin"   # setup-monitoring.sh calls "kubectl": give it the admin one
printf '#!/bin/sh\nexec docker exec -i -w /infra %s kubectl "$@"\n' "$P-server" > "$WORK/bin/kubectl"; chmod +x "$WORK/bin/kubectl"
export METRICS_ENV_FILE="$WORK/env" GRAFANA_CONTAINER="$P-grafana"
setup() { PATH="$WORK/bin:$PATH" infra/k3s/setup-monitoring.sh "$@"; }
setup apply >"$WORK/out" 2>&1 || { cat "$WORK/out"; admin -n monitoring get pods; fail "setup-monitoring.sh apply"; }
printf 'NEXUS_USER=keep-me\nK3S_METRICS_TOKEN=old\n' > "$WORK/env"
setup token > "$WORK/out"
token() { sed -n 's/^K3S_METRICS_TOKEN=//p' "$WORK/env"; }
[[ "$(token)" == ey*.*.* && "$(head -n1 "$WORK/env")" = NEXUS_USER=keep-me && "$(wc -l < "$WORK/env")" = 2 ]] || fail "token in .env"
[ "$(stat -c %a "$WORK/env")" = 600 ] || fail ".env is not mode 600"
grep -qF "$(token)" "$WORK/out" && fail "setup-monitoring.sh printed the token"
pass "kube-state-metrics runs; the token is in .env (mode 600), not on the screen, and other settings stay"

admin -n monitoring get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' > "$WORK/ca.crt"
grafana() {
  docker rm -f "$P-grafana" >/dev/null 2>&1 || true
  docker run -d --name "$P-grafana" --network "$P" -p 127.0.0.1::3000 --cap-drop ALL --security-opt no-new-privileges:true \
    -e GF_SECURITY_ADMIN_PASSWORD=test-only -e METRICS_READER_PASSWORD=unused -e K3S_API_HOST="$P-server" -e K3S_METRICS_TOKEN="$(token)" \
    -e NO_PROXY='*' -e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_PLUGINS_PREINSTALL_DISABLED=true \
    -v "$PWD/infra/metrics/grafana/provisioning:/etc/grafana/provisioning:ro" -v "$PWD/infra/metrics/grafana/dashboards:/etc/grafana/dashboards:ro" \
    -v "$WORK/ca.crt:/etc/grafana/k3s-server-ca.crt:ro" "$GRAFANA_IMAGE" >/dev/null
  URL="http://$(docker port "$P-grafana" 3000 | head -n1)"
  for _ in {1..60}; do curl -sf --noproxy '*' "$URL/api/health" >/dev/null && return; sleep 1; done; docker logs "$P-grafana" | tail; fail "Grafana does not start"
}
grafana
for _ in {1..90}; do setup check >"$WORK/out" 2>&1 && break; sleep 2; done
cat "$WORK/out"; grep -q 'CHECK PASSED' "$WORK/out" || fail "setup-monitoring.sh check"
pass "Grafana's account reads Prometheus and nothing else"

echo "=== Dashboard queries, through Grafana's own data source"
cat > "$WORK/panels.py" <<'PY'
import base64, json, sys, time, urllib.request
url, path = sys.argv[1:3]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def ask(expr, ref="A", fmt="table"):
    now = int(time.time() * 1000)
    body = {"from": str(now - 600000), "to": str(now), "queries": [{"refId": ref, "datasource": {"uid": "k3s-prometheus"},
            "expr": expr, "instant": True, "range": False, "format": fmt, "intervalMs": 15000, "maxDataPoints": 100}]}
    r = urllib.request.Request(url + "/api/ds/query", json.dumps(body).encode(), {"Content-Type": "application/json",
        "Authorization": "Basic " + base64.b64encode(b"admin:test-only").decode()})
    try: res = json.load(opener.open(r))["results"][ref]
    except urllib.error.HTTPError as e: raise SystemExit(f"FAIL: {expr}\n{e.read().decode()}")
    rows = []
    for f in res["frames"]:
        names = [x["name"] for x in f["schema"]["fields"]]
        labels = {k: v for x in f["schema"]["fields"] for k, v in x.get("labels", {}).items()}
        rows += [{**labels, **dict(zip(names, v))} for v in zip(*f["data"]["values"])]
    return rows
def value(row): return next(v for k, v in row.items() if k.startswith("Value"))
panels = [p for p in json.load(open(path))["panels"] if p.get("targets")]
def run():
    got = {}
    for p in panels:
        for t in p["targets"]:
            got[p["title"], t["refId"]] = ask(t["expr"].replace("$namespace", "demo").replace("$__range", "10m").replace("$__rate_interval", "1m"))
    return got
def problems(g):
    by = lambda title, ref: {r.get("pod", r.get("node")): r for r in g[title, ref]}
    one = lambda title: value(g[title, "A"][0]) if g[title, "A"] else None
    c = lambda ref: by("Containers", ref)
    st, last = {k: v["status"] for k, v in c("B").items()}, {k: v["reason"] for k, v in c("E").items()}
    v = lambda ref, pod: value(c(ref)[pod]) if pod in c(ref) else None
    n = lambda ref: value(g["Nodes", ref][0]) if g["Nodes", ref] else None
    every = {"busy", "crashing", "greedy", "unlimited"}
    checks = {
        "nodes not ready is 0": one("Nodes not ready") == 0, "2 pods not ready": one("Pods not ready") == 2,
        "restarts counted": (one("Restarts") or 0) >= 2, "1 container killed for memory": one("Killed for memory") == 1,
        "1 container without a memory limit": one("No memory limit") == 1, "running pods": (one("Running pods") or 0) >= 2,
        "one row per container": all(len(g["Containers", r]) == 4 and set(c(r)) == every for r in "ABCD"),
        "node of a container": all(r["node"] == "server" for r in g["Containers", "A"]),
        "status": st.get("busy") == "Running" and st.get("crashing") in ("CrashLoopBackOff", "Error"),
        "ready": v("C", "busy") == 1 and v("C", "crashing") == 0,
        "last stop": last.get("crashing") == "Error" and last.get("greedy") == "OOMKilled" and "busy" not in last,
        "CPU of limit (0.1 cores)": abs((v("G", "busy") or 0) - (v("F", "busy") or 9) / 0.1) < 0.5 and v("G", "busy") > 0.5, "memory of limit": 0 < (v("I", "busy") or 0) < 1,
        "no limit, no percentage": v("H", "unlimited") is not None and v("I", "unlimited") is None and v("G", "unlimited") is None,
        "node ready, with pods and use": n("B") == 1 and (n("C") or 0) >= 4 and 0 < (n("D") or 0) and 0 < (n("E") or 0) <= 1,
        "memory, CPU and restart charts": "busy" in by("Memory, share of the limit", "A") and "busy" in by("CPU, share of the limit", "A") and "crashing" in by("Restarts per hour", "A"),
    }
    if throttling: checks["busy pod is throttled"] = value(by("CPU throttling", "A").get("busy", {"Value": 0})) > 0.5
    return [k for k, ok in checks.items() if not ok], len(checks), sum(len(p["targets"]) for p in panels)
# A cloud sandbox may not enforce CPU limits; cAdvisor then has no throttling numbers.
throttling = bool(ask("container_cpu_cfs_periods_total"))
for _ in range(40):   # crash loops and rates need a minute to build up
    g = run(); bad, total, queries = problems(g)
    if not bad: break
    time.sleep(3)
else:
    for k, rows in g.items(): print(k, rows)
    raise SystemExit("FAIL: " + ", ".join(bad))
print(f"PASS: {queries} dashboard queries, {total} known answers" + ("" if throttling else "; NOT CHECKED here: CPU throttling (this host does not enforce CPU limits)"))
PY
python3 -I "$WORK/panels.py" "$URL" "$PWD/infra/metrics/grafana/dashboards/container-health.json" || fail "dashboard queries"

echo "=== What must fail"
admin -n monitoring scale deployment kube-state-metrics --replicas=0 >/dev/null
# The metrics can run out between two queries of one check, so wait for this line, not for any failure.
for _ in {1..40}; do setup check >"$WORK/out" 2>&1 || true; grep -q 'FAIL  containers with a restart count' "$WORK/out" && break; sleep 2; done
grep -q 'FAIL  containers with a restart count' "$WORK/out" || { cat "$WORK/out"; fail "check passed without kube-state-metrics"; }
pass "check names kube-state-metrics when it is gone"
admin -n monitoring scale deployment kube-state-metrics --replicas=1 >/dev/null
OUTSIDE="$(admin -n monitoring get service kube-state-metrics -o jsonpath='{.spec.clusterIP}')"
admin -n monitoring rollout status deployment/kube-state-metrics --timeout=60s >/dev/null
reads() { admin -n "$1" exec "$2" -- wget -q -T 4 -O /dev/null "http://$OUTSIDE:8080/metrics" >/dev/null 2>&1; }
reads monitoring deploy/prometheus-server || fail "control: Prometheus cannot read kube-state-metrics"
if reads demo unlimited; then fail "a pod in another namespace reads kube-state-metrics"; fi
pass "a pod in another namespace cannot read kube-state-metrics"
setup revoke >/dev/null; sleep 12   # the API server caches a valid token for about 10 seconds
if setup check >"$WORK/out" 2>&1; then fail "a revoked token still works"; fi
grep -q Unauthorized "$WORK/out" || { cat "$WORK/out"; fail "revoked token: another error"; }
pass "a revoked token is refused"
echo "ALL CHECKS PASSED"
