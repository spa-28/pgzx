\set ON_ERROR_STOP on
\set sql4d_disposable ''
\getenv sql4d_disposable PGZX_TEST_DISPOSABLE
SELECT :'sql4d_disposable'='1' AS sql4d_login_disposable \gset
\if :sql4d_login_disposable
\else
DO $check$ BEGIN RAISE EXCEPTION 'login probe requires PGZX_TEST_DISPOSABLE=1'; END $check$;
\endif
-- Require PG17+ and private inherited endpoints before creating a DB or opening any connection.
\set sql4d_login_host ''
\set sql4d_login_port ''
\set sql4d_login_user ''
\getenv sql4d_login_host PGHOST
\getenv sql4d_login_port PGPORT
\getenv sql4d_login_user PGUSER
SELECT current_setting('server_version_num')::integer >= 170000 AND left(:'sql4d_login_host',1)='/'
       AND :'sql4d_login_port' ~ '^[0-9]+$' AND :'sql4d_login_port'=current_setting('port')
       AND :'sql4d_login_user'<>'' AND inet_server_addr() IS NULL AS sql4d_login_private \gset
\if :sql4d_login_private
\else
DO $check$ BEGIN RAISE EXCEPTION 'login probe requires explicit private disposable connection settings'; END $check$;
\endif
SELECT current_database() AS sql4d_original_database \gset
CREATE DATABASE pgzx_sql4d_login;
\connect pgzx_sql4d_login
-- This is the control connection: it stays open until the binding is removed.
CREATE EXTENSION demo_login SCHEMA public;
DO $check$ BEGIN
  IF public.login_seen() IS DISTINCT FROM false OR
     (SELECT e.evtfoid='public.login_event()'::regprocedure AND e.evtevent='login' AND e.evttags IS NULL
      FROM pg_catalog.pg_event_trigger e WHERE e.evtname='pgzx_demo_login') IS DISTINCT FROM true OR
     NOT EXISTS (SELECT FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension x ON x.oid=d.refobjid
       WHERE d.classid='pg_catalog.pg_event_trigger'::regclass
         AND d.objid=(SELECT oid FROM pg_catalog.pg_event_trigger WHERE evtname='pgzx_demo_login')
         AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.deptype='e' AND x.extname='demo_login') THEN
    RAISE EXCEPTION 'login install identity or initial control receipt differs';
  END IF;
END $check$;
-- No default DB/endpoint fallback; child inherits the validated socket/port/user.
-- -w also fails rather than prompting; errors and empty output both fail closed.
\set sql4d_login_child `psql -X -w -A -t -v ON_ERROR_STOP=1 -d pgzx_sql4d_login -c 'SELECT public.login_seen()::integer'`
\if :SHELL_ERROR
DO $check$ BEGIN RAISE EXCEPTION 'isolated login child psql failed'; END $check$;
\endif
SELECT :'sql4d_login_child'='1' AS sql4d_login_child_ok \gset
\if :sql4d_login_child_ok
\else
DO $check$ BEGIN RAISE EXCEPTION 'fresh login connection has no native receipt'; END $check$;
\endif
DO $check$ BEGIN
  IF public.login_seen() IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'child login receipt leaked into the open control backend';
  END IF;
END $check$;
DROP EXTENSION demo_login;
DO $check$ BEGIN
  IF EXISTS (SELECT FROM pg_catalog.pg_event_trigger WHERE evtname='pgzx_demo_login') THEN
    RAISE EXCEPTION 'login binding survived DROP EXTENSION';
  END IF;
END $check$;
\connect :sql4d_original_database
DROP DATABASE pgzx_sql4d_login;
\echo SQL4D login native LOGIN, backend-local receipt and isolated control connection passed
