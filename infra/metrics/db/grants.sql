-- Logins for the dashboard (MCO-75). Run by setup-db.sh, which sets the two passwords.
-- Starts from nothing every time, so a grant removed here is also removed in the database.
SELECT 'CREATE ROLE grafana_reader LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'grafana_reader') \gexec
SELECT 'CREATE ROLE metrics_writer LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'metrics_writer') \gexec
ALTER ROLE grafana_reader NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 20;
ALTER ROLE metrics_writer NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 5;
ALTER ROLE grafana_reader SET default_transaction_read_only = on;
ALTER ROLE grafana_reader SET statement_timeout = '30s';
DROP OWNED BY grafana_reader;   -- revokes every earlier grant (neither login owns any object)
DROP OWNED BY metrics_writer;

GRANT CONNECT ON DATABASE :"DBNAME" TO grafana_reader, metrics_writer;
GRANT USAGE ON SCHEMA metrics TO grafana_reader, metrics_writer;
GRANT SELECT ON ALL TABLES IN SCHEMA metrics TO grafana_reader;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA metrics TO metrics_writer;

-- DefectDojo's tables: named columns only. SELECT on all tables would also hand out the API keys
-- (authtoken_token), password hashes (auth_user), sessions and the Jira token (dojo_jira_instance).
GRANT USAGE ON SCHEMA public TO grafana_reader;
GRANT SELECT (id, title, severity, date, active, is_mitigated, mitigated, duplicate, false_p, out_of_scope,
              risk_accepted, created, test_id) ON public.dojo_finding TO grafana_reader;
GRANT SELECT (id, title, engagement_id) ON public.dojo_test TO grafana_reader;
GRANT SELECT (id, name, product_id) ON public.dojo_engagement TO grafana_reader;
GRANT SELECT (id, name) ON public.dojo_product TO grafana_reader;
GRANT SELECT (id, test_id, created) ON public.dojo_test_import TO grafana_reader;
