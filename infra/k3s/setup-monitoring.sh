#!/usr/bin/env bash
# Container health metrics (MCO-89). Run by an admin on the control-plane node, with an admin
# kubeconfig, on the host that also runs infra/metrics. Safe to run again.
#
#   setup-monitoring.sh apply    kube-state-metrics, and the account Grafana reads Prometheus with
#   setup-monitoring.sh token    write a new token for that account, valid for 90 days, to
#                                infra/metrics/.env (never printed); then: docker compose up -d
#   setup-monitoring.sh check    from inside the Grafana container: is every metric there, and is
#                                everything else refused?
#   setup-monitoring.sh revoke   make every token issued so far invalid
# Env: METRICS_ENV_FILE (default infra/metrics/.env), TOKEN_DURATION (default 2160h),
#      GRAFANA_CONTAINER (default metrics-grafana)
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring
ENV_FILE="${METRICS_ENV_FILE:-../metrics/.env}"

# The token stays inside the container and goes to curl on stdin, so no process list shows it.
# "kubernetes" is a name in the API server's certificate; the address behind it comes from K3S_API_HOST.
api() {   # api <method> <path> -> body, then the HTTP status on the last line
  # shellcheck disable=SC2016  # the variables belong to the container's shell
  docker exec "${GRAFANA_CONTAINER:-metrics-grafana}" sh -c '
    printf "header = \"Authorization: Bearer %s\"\n" "$K3S_METRICS_TOKEN" |
      curl -sS --noproxy "*" --max-time 15 -K - --cacert /etc/grafana/k3s-server-ca.crt \
        --connect-to "kubernetes:6443:$K3S_API_HOST:6443" -X "$1" -w "\n%{http_code}" "https://kubernetes:6443$2"' _ "$1" "$2" 2>&1
}
PROM="/api/v1/namespaces/$NS/services/prometheus-server:80/proxy"
FAILED=0
has() {   # has <what> <metric or query, URL-encoded>
  local out n
  out="$(api GET "$PROM/api/v1/query?query=count($2)")" || true
  n="$(sed -n 's/.*"value":\[[^,]*,"\([0-9]*\)"\].*/\1/p' <<< "$out")"
  if [ -n "$n" ]; then echo "PASS  $1: $n"; else echo "FAIL  $1: ${out:0:300}"; FAILED=1; fi
}
refused() {   # refused <what> <method> <path>
  local code; code="$(api "$2" "$3" | tail -n1)"
  if [ "$code" = 403 ]; then echo "PASS  $1: refused"; else echo "FAIL  $1: HTTP $code"; FAILED=1; fi
}

case "${1:-}" in
  apply)
    kubectl -n "$NS" get service prometheus-server >/dev/null   # stop here if Prometheus is not there
    kubectl apply -f monitoring.yaml
    kubectl -n "$NS" rollout status deployment/kube-state-metrics --timeout=180s
    ;;
  token)
    [ -f "$ENV_FILE" ] || { echo "$ENV_FILE is missing: run infra/metrics/setup-db.sh first" >&2; exit 1; }
    umask 077
    TOKEN="$(kubectl -n "$NS" create token grafana-reader --duration="${TOKEN_DURATION:-2160h}")"
    { grep -v '^K3S_METRICS_TOKEN=' "$ENV_FILE" || true; printf 'K3S_METRICS_TOKEN=%s\n' "$TOKEN"; } > "$ENV_FILE.new"
    mv "$ENV_FILE.new" "$ENV_FILE"
    echo "New token stored in $ENV_FILE. Next: cd infra/metrics && docker compose up -d"
    ;;
  check)
    has "nodes with CPU and memory use (cAdvisor)"      'container_memory_working_set_bytes%7Bid=%22/%22%7D'
    has "containers with CPU use (cAdvisor)"            'container_cpu_usage_seconds_total%7Bcontainer!=%22%22%7D'
    has "containers with a restart count (kube-state-metrics)" 'kube_pod_container_status_restarts_total'
    has "CPU and memory limits (kube-state-metrics)"    'kube_pod_container_resource_limits'
    has "nodes (kube-state-metrics)"                    'kube_node_info'
    refused "reading secrets"                GET  "/api/v1/namespaces/$NS/secrets"
    refused "reading pods"                   GET  "/api/v1/pods"
    refused "another service"                GET  "/api/v1/namespaces/$NS/services/kube-state-metrics:8080/proxy/metrics"
    refused "a write to Prometheus (reload)" POST "$PROM/-/reload"
    [ "$FAILED" -eq 0 ] || { echo "CHECK FAILED" >&2; exit 1; }
    echo "CHECK PASSED"
    ;;
  revoke) kubectl -n "$NS" delete serviceaccount grafana-reader && kubectl apply -f monitoring.yaml ;;
  *) echo "usage: setup-monitoring.sh apply | token | check | revoke" >&2; exit 64 ;;
esac
