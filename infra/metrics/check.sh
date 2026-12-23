#!/usr/bin/env bash
# Is the dashboard still reading the right things, and nothing more (MCO-75)? Run after setup and
# after every DefectDojo upgrade: the queries depend on DefectDojo's internal tables.
#
#   infra/metrics/check.sh       on the homelab host
#
# As grafana_reader: every function the panels call must answer, and the tables that hold secrets,
# finding descriptions and writes must be refused. Prints counts to compare with DefectDojo's own pages.
# Env: DD_DB_CONTAINER, DD_DB_NAME, DD_DB_USER as in setup-db.sh. Exit 1 if any check fails.
set -euo pipefail
CONTAINER="${DD_DB_CONTAINER:-dd-postgres}"
DB="${DD_DB_NAME:-defectdojo}"; DB_USER="${DD_DB_USER:-defectdojo}"
FAILED=0
as_reader() { docker exec -i "${CONTAINER}" psql -X -A -t -q -v ON_ERROR_STOP=1 -U "${DB_USER}" -d "${DB}" -c "SET ROLE grafana_reader" -c "$1" 2>&1; }

works() {   # works <what> <query>
  local out
  if out="$(as_reader "$2")"; then echo "PASS  $1: ${out//$'\n'/, }"; else echo "FAIL  $1: ${out}"; FAILED=1; fi
}
refused() {   # refused <what> <query>
  local out
  if out="$(as_reader "$2")"; then echo "FAIL  $1: allowed"; FAILED=1
  elif [[ "${out}" == *"permission denied"* ]]; then echo "PASS  $1: refused"
  else echo "FAIL  $1: ${out}"; FAILED=1; fi   # e.g. the table was renamed: look at it
}
works "open findings (CI)"          "SELECT severity || ' ' || count(*) FROM metrics.findings() WHERE state='open' AND source_tool<>'Dependency-Track' GROUP BY severity ORDER BY 1"
works "open findings (Dependency-Track)" "SELECT count(*) FROM metrics.findings() WHERE state='open' AND source_tool='Dependency-Track'"
works "closures counted / excluded" "SELECT count(*) FILTER (WHERE excluded_because IS NULL) || ' / ' || count(excluded_because) FROM metrics.closures()"
works "scanner reports seen / expected" "SELECT count(last_report) || ' / ' || count(*) FROM metrics.last_reports()"
works "evidence bundles, GitLab pipelines" "SELECT (SELECT count(*) FROM metrics.release_run) || ', ' || (SELECT count(*) FROM metrics.gitlab_pipeline)"
works "latest run per CI tool"      "SELECT ci_tool || ' ' || status || coalesce(' ' || run, '') FROM metrics.latest_runs()"
works "collector"                   "SELECT source || ' ' || message FROM metrics.collector_run ORDER BY 1"
for source in config nexus gitlab github; do   # the last run of each must have worked; no row = it has not run yet
  ok="$(as_reader "SELECT coalesce(last_success = last_attempt, false) FROM metrics.collector_run WHERE source = '${source}'")" || true
  case "${ok}" in
    t)  ;;
    "") echo "NOTE  collector ${source}: has not run yet" ;;
    *)  echo "FAIL  collector ${source}: the last run failed (docker compose logs metrics-collector)"; FAILED=1 ;;
  esac
done
refused "API keys"                  "SELECT key FROM public.authtoken_token"
refused "password hashes"           "SELECT password FROM public.auth_user"
refused "sessions"                  "SELECT session_data FROM public.django_session"
refused "Jira token"                "SELECT password FROM public.dojo_jira_instance"
refused "system settings"           "SELECT * FROM public.dojo_system_settings"
refused "finding descriptions"      "SELECT description FROM public.dojo_finding"
refused "changing a finding"        "SET default_transaction_read_only = off; UPDATE public.dojo_finding SET active = false"
refused "changing the metrics"      "SET default_transaction_read_only = off; DELETE FROM metrics.release_run"
[ "${FAILED}" -eq 0 ] || { echo "CHECK FAILED" >&2; exit 1; }
echo "CHECK PASSED"
