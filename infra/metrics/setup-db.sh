#!/usr/bin/env bash
# Database logins and the "metrics" schema for the dashboard (MCO-75). Run on the homelab host,
# with DefectDojo up. Safe to run again: after a DefectDojo upgrade, or to apply a changed
# schema.sql or grants.sql. Passwords already in .env are kept.
#
#   infra/metrics/setup-db.sh
#   infra/metrics/setup-db.sh --rotate     new passwords for both logins (then: docker compose up -d)
#
# Creates, in DefectDojo's PostgreSQL server (container dd-postgres):
#   schema metrics     tables and functions the dashboard uses (db/schema.sql)
#   grafana_reader     read-only: named columns of five DefectDojo tables, plus schema metrics
#   metrics_writer     the collector: schema metrics only, nothing of DefectDojo
# Writes .env (mode 600) with generated passwords. Never prints a password.
#
# Env: DD_DB_CONTAINER (default dd-postgres), DD_DB_NAME / DD_DB_USER (default defectdojo),
#      METRICS_ENV_FILE (default infra/metrics/.env; the test uses its own)
set -euo pipefail
cd "$(dirname "$0")"
CONTAINER="${DD_DB_CONTAINER:-dd-postgres}"
DB="${DD_DB_NAME:-defectdojo}"; DB_USER="${DD_DB_USER:-defectdojo}"
ENV_FILE="${METRICS_ENV_FILE:-.env}"
ROTATE=no
case "${1:-}" in '') ;; --rotate) ROTATE=yes ;; *) echo "usage: setup-db.sh [--rotate]" >&2; exit 2 ;; esac
umask 077

docker exec "${CONTAINER}" pg_isready -q -U "${DB_USER}" -d "${DB}" \
  || { echo "PostgreSQL in ${CONTAINER} does not answer: is DefectDojo up?" >&2; exit 1; }

[ -f "${ENV_FILE}" ] || cp .env.example "${ENV_FILE}"
chmod 600 "${ENV_FILE}"
get() { sed -n "s/^$1=//p" "${ENV_FILE}" | tail -n1; }
fill() {   # fill <NAME> <rotate yes|no>: generate a value unless there is a real one already
  local now; now="$(get "$1")"
  if [ "$2" = no ] && [ -n "${now}" ] && [ "${now}" != change-me ]; then return 0; fi
  local new; new="$(openssl rand -hex 24)"
  { grep -v "^$1=" "${ENV_FILE}" || true; printf '%s=%s\n' "$1" "${new}"; } > "${ENV_FILE}.new"
  mv "${ENV_FILE}.new" "${ENV_FILE}"
}
fill GRAFANA_ADMIN_PASSWORD no   # Grafana reads it on first start only; change it in Grafana after that
fill METRICS_READER_PASSWORD "${ROTATE}"
fill METRICS_WRITER_PASSWORD "${ROTATE}"
READER="$(get METRICS_READER_PASSWORD)"; WRITER="$(get METRICS_WRITER_PASSWORD)"
for p in "${READER}" "${WRITER}"; do
  [[ "${p}" =~ ^[A-Za-z0-9_-]{16,}$ ]] || { echo "Passwords in .env: 16 or more letters, digits, - or _" >&2; exit 2; }
done

# Everything goes in on stdin (no password on a command line) and in one transaction. The server
# log could keep an ALTER ROLE ... PASSWORD statement, so logging is off for this session.
{
  echo "SET log_statement = 'none'; SET log_min_error_statement = 'panic'; SET client_min_messages = warning;"
  cat db/schema.sql db/grants.sql
  printf "ALTER ROLE grafana_reader PASSWORD '%s';\nALTER ROLE metrics_writer PASSWORD '%s';\n" "${READER}" "${WRITER}"
} | docker exec -i "${CONTAINER}" psql -X -q -v ON_ERROR_STOP=1 --single-transaction -U "${DB_USER}" -d "${DB}" -f - >/dev/null

echo "Schema metrics and the logins grafana_reader and metrics_writer are ready in ${CONTAINER}/${DB}."
echo "Passwords are in ${ENV_FILE} (mode 600)."
echo "Next: set NEXUS_USER and NEXUS_PASSWORD there if Nexus needs a login, then"
echo "  docker compose up -d --build && ./check.sh"
