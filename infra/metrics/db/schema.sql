-- The "metrics" schema (MCO-75), inside DefectDojo's database but owned by its own objects:
-- DefectDojo's migrations only touch schema "public". It holds nothing that cannot be collected
-- again, so dropping it is safe: DROP SCHEMA metrics CASCADE; then run setup-db.sh.
-- Applied by setup-db.sh; safe to run again.
--
-- The functions are the ONLY place that reads DefectDojo's tables. They are SECURITY INVOKER
-- (the default), so they can read no more than the login that calls them. Functions with a string
-- body, not views: PostgreSQL refuses to change a column that a view uses, which would break a
-- DefectDojo upgrade.
CREATE SCHEMA IF NOT EXISTS metrics;
-- Dropped first because CREATE OR REPLACE cannot change a function's result columns.
DROP FUNCTION IF EXISTS metrics.closures(), metrics.last_reports(), metrics.duplicates(), metrics.findings(),
  metrics.latest_runs();

CREATE TABLE IF NOT EXISTS metrics.release_run (    -- one per evidence bundle in Nexus
  asset_path    text PRIMARY KEY,
  sha256        text NOT NULL,
  stored_at     timestamptz NOT NULL,
  ci_tool       text NOT NULL,
  run_id        text NOT NULL,
  release_tag   text NOT NULL,
  commit_sha    text NOT NULL,
  outcome       text NOT NULL,
  signature_stored boolean NOT NULL                 -- a .sig file is next to the zip; not verified here
);
ALTER TABLE metrics.release_run ADD COLUMN IF NOT EXISTS run_url text;   -- NULL: bundle not read since the column exists
CREATE TABLE IF NOT EXISTS metrics.gate_result (    -- the gates in that bundle's evidence.json
  asset_path    text NOT NULL REFERENCES metrics.release_run ON DELETE CASCADE,
  gate          text NOT NULL,
  result        text NOT NULL,
  PRIMARY KEY (asset_path, gate)
);
CREATE TABLE IF NOT EXISTS metrics.gitlab_pipeline (
  id            bigint PRIMARY KEY,
  iid           integer NOT NULL,
  status        text NOT NULL,
  created_at    timestamptz NOT NULL,
  updated_at    timestamptz NOT NULL,
  duration_s    integer,                            -- running time, without the wait for approval
  web_url       text NOT NULL
);
CREATE TABLE IF NOT EXISTS metrics.gitlab_job (     -- retried jobs included
  id            bigint PRIMARY KEY,
  pipeline_id   bigint NOT NULL REFERENCES metrics.gitlab_pipeline ON DELETE CASCADE,
  name          text NOT NULL,
  stage         text NOT NULL,
  status        text NOT NULL,
  allow_failure boolean NOT NULL,
  created_at    timestamptz NOT NULL,
  web_url       text NOT NULL
);
CREATE TABLE IF NOT EXISTS metrics.github_run (     -- the last 100 pipeline runs of main
  id            bigint PRIMARY KEY,
  run_number    integer NOT NULL,
  status        text NOT NULL,                      -- the result once it has completed
  started_at    timestamptz NOT NULL,
  web_url       text NOT NULL
);
CREATE TABLE IF NOT EXISTS metrics.coverage_design (    -- config/coverage.json, "controls"
  position      integer NOT NULL,
  control       text NOT NULL,
  ci_tool       text NOT NULL,
  state         text NOT NULL,
  PRIMARY KEY (control, ci_tool)
);
CREATE TABLE IF NOT EXISTS metrics.expected_report (    -- config/coverage.json, "expected_reports"
  test_title    text NOT NULL,
  ci_tool       text NOT NULL,
  PRIMARY KEY (test_title, ci_tool)
);
CREATE TABLE IF NOT EXISTS metrics.mttr_exclusion (     -- config/mttr-exclusions.json
  id            text PRIMARY KEY,
  test_title_like text NOT NULL,
  closed_from   timestamptz NOT NULL,
  closed_to     timestamptz NOT NULL,
  reason        text NOT NULL,
  ci_tool       text                                -- NULL: every CI tool
);
CREATE TABLE IF NOT EXISTS metrics.collector_run (      -- last attempt per source
  source        text PRIMARY KEY,
  last_attempt  timestamptz NOT NULL,
  last_success  timestamptz,
  message       text NOT NULL
);

-- Findings of the product, one row each, without duplicates. source_tool is the CI tool that
-- reported it, or Dependency-Track.
CREATE FUNCTION metrics.findings()
RETURNS TABLE (id integer, title text, severity text, found_on date, scanner text, test_title text, source_tool text,
               state text, first_seen timestamptz, closed_at timestamptz)
LANGUAGE sql STABLE AS $$
  SELECT f.id, f.title::text, f.severity::text, f.date,
         CASE WHEN t.title LIKE 'Dependency-Track %' THEN 'Dependency-Track'
              ELSE regexp_replace(coalesce(t.title, 'untitled test'), ' \(.*\)$', '') END,
         coalesce(t.title, 'untitled test'),
         CASE WHEN e.name LIKE 'Dependency-Track%' THEN 'Dependency-Track'
              ELSE regexp_replace(e.name, '^CI (.*) main$', '\1') END,
         CASE WHEN f.false_p OR f.out_of_scope THEN 'not a finding'
              WHEN f.is_mitigated THEN 'closed'
              WHEN f.risk_accepted THEN 'accepted'
              WHEN f.active THEN 'open'
              ELSE 'inactive' END,
         f.created, CASE WHEN f.is_mitigated THEN f.mitigated END
  FROM public.dojo_finding f
  JOIN public.dojo_test t ON t.id = f.test_id
  JOIN public.dojo_engagement e ON e.id = t.engagement_id
  JOIN public.dojo_product p ON p.id = e.product_id
  WHERE p.name = 'mission-control' AND NOT f.duplicate
    AND (e.name LIKE 'CI % main' OR e.name LIKE 'Dependency-Track%')
$$;

-- Copies that DefectDojo marked as duplicates of another finding of the product.
CREATE FUNCTION metrics.duplicates()
RETURNS TABLE (id integer)
LANGUAGE sql STABLE AS $$
  SELECT f.id
  FROM public.dojo_finding f
  JOIN public.dojo_test t ON t.id = f.test_id
  JOIN public.dojo_engagement e ON e.id = t.engagement_id
  JOIN public.dojo_product p ON p.id = e.product_id
  WHERE p.name = 'mission-control' AND f.duplicate AND e.name LIKE 'CI % main'
$$;

-- Closed CI findings with their time to fix, and why a closure does not count as a fix.
-- A reopened finding is not closed, so it is not here; when it closes for good, the time runs from
-- the first time it was seen. Dependency-Track is left out: it repeats a CVE once per release.
CREATE FUNCTION metrics.closures()
RETURNS TABLE (id integer, severity text, scanner text, first_seen timestamptz,
               closed_at timestamptz, days_to_fix double precision, excluded_because text)
LANGUAGE sql STABLE AS $$
  SELECT f.id, f.severity, f.scanner, f.first_seen, f.closed_at,
         extract(epoch FROM f.closed_at - f.first_seen) / 86400.0,
         (SELECT x.reason FROM metrics.mttr_exclusion x
          WHERE f.test_title LIKE x.test_title_like
            AND (x.ci_tool IS NULL OR x.ci_tool = f.source_tool)
            AND f.closed_at >= x.closed_from AND f.closed_at < x.closed_to
          ORDER BY x.id LIMIT 1)
  FROM metrics.findings() f
  WHERE f.state = 'closed' AND f.closed_at IS NOT NULL AND f.source_tool <> 'Dependency-Track'
$$;

-- Last import per expected scanner report and CI tool.
CREATE FUNCTION metrics.last_reports()
RETURNS TABLE (test_title text, ci_tool text, last_report timestamptz)
LANGUAGE sql STABLE AS $$
  SELECT x.test_title, x.ci_tool, max(i.created)
  FROM metrics.expected_report x
  LEFT JOIN (public.dojo_test t
             JOIN public.dojo_engagement e ON e.id = t.engagement_id
             JOIN public.dojo_product p ON p.id = e.product_id AND p.name = 'mission-control'
             JOIN public.dojo_test_import i ON i.test_id = t.id)
    ON t.title = x.test_title AND e.name = 'CI ' || x.ci_tool || ' main'
  GROUP BY x.test_title, x.ci_tool
$$;

-- Latest pipeline run of main per CI tool. GitLab and GitHub come from their public APIs. Azure DevOps
-- and Jenkins need a login for that, so their last evidence bundle stands in: it is written at the
-- end of a run, so a run in progress, or one that stopped before the bundle, is not seen.
CREATE FUNCTION metrics.latest_runs()
RETURNS TABLE (ci_tool text, status text, last_run timestamptz, last_passed timestamptz, run text, url text, source text)
LANGUAGE sql STABLE AS $$
  WITH runs AS (
    SELECT 'GitLab' AS ci_tool, status AS raw, created_at AS at, '#' || iid AS run, web_url AS url
    FROM metrics.gitlab_pipeline
    UNION ALL
    SELECT 'GitHub', status, started_at, '#' || run_number, web_url FROM metrics.github_run
    UNION ALL
    SELECT ci_tool, outcome, stored_at, '#' || run_id, run_url FROM metrics.release_run
    WHERE ci_tool IN ('Azure DevOps', 'Jenkins')
  ), named AS (
    SELECT *, CASE WHEN raw IN ('success', 'DEPLOYED AND VERIFIED') THEN 'passed'
                   WHEN raw IN ('failed', 'failure', 'FAILED', 'timed_out', 'startup_failure') THEN 'failed'
                   WHEN raw IN ('canceled', 'canceling', 'cancelled') THEN 'cancelled'
                   WHEN raw IN ('manual', 'waiting', 'action_required') THEN 'waiting for approval'
                   WHEN raw IN ('running', 'in_progress') THEN 'running'
                   WHEN raw IN ('created', 'pending', 'preparing', 'waiting_for_resource', 'scheduled',
                                'queued', 'requested') THEN 'queued'
                   ELSE lower(raw) END AS status
    FROM runs
  )
  SELECT t.ci_tool, coalesce(l.status, 'no run recorded'), l.at,
         (SELECT max(p.at) FROM named p WHERE p.ci_tool = t.ci_tool AND p.status = 'passed'),
         l.run, l.url, t.source
  FROM (VALUES (1, 'GitLab', 'GitLab API'), (2, 'GitHub', 'GitHub API'),
               (3, 'Azure DevOps', 'last evidence bundle'), (4, 'Jenkins', 'last evidence bundle')) t (n, ci_tool, source)
  LEFT JOIN LATERAL (SELECT * FROM named x WHERE x.ci_tool = t.ci_tool ORDER BY x.at DESC LIMIT 1) l ON true
  ORDER BY t.n
$$;
