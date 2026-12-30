\set ON_ERROR_STOP on
\set sql4d_disposable ''
\getenv sql4d_disposable PGZX_TEST_DISPOSABLE
SELECT :'sql4d_disposable'='1' AS sql4d_events_disposable \gset
\if :sql4d_events_disposable
\else
DO $check$ BEGIN RAISE EXCEPTION 'event fixtures require PGZX_TEST_DISPOSABLE=1'; END $check$;
\endif
\if :{?sql4d_after_move}
\else
DO $check$ BEGIN RAISE EXCEPTION 'event fixtures require the check.sql installation phases'; END $check$;
\endif
-- The same assertions run around the existing ALTER EXTENSION SET SCHEMA.
\if :sql4d_after_move
SELECT pg_temp.sql4d_events('moved');
-- This role exists only inside this rollback-only disposable-cluster transaction.
BEGIN;
CREATE ROLE pgzx_sql4d_unprivileged NOSUPERUSER NOLOGIN;
-- Rule out a schema lookup failure with the same SQLSTATE as the trigger denial.
GRANT USAGE ON SCHEMA moved TO pgzx_sql4d_unprivileged;
SET LOCAL ROLE pgzx_sql4d_unprivileged;
DO $check$ BEGIN
  BEGIN
    CREATE EVENT TRIGGER pgzx_demo_denied ON ddl_command_end EXECUTE FUNCTION moved.demo_event();
    RAISE EXCEPTION 'non-superuser created an event trigger';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $check$;
RESET ROLE;
DROP EXTENSION demo CASCADE;
DO $check$ BEGIN
  IF EXISTS (SELECT FROM pg_catalog.pg_event_trigger
             WHERE evtname IN ('pgzx_demo_start','pgzx_demo_end','pgzx_demo_drop','pgzx_demo_rewrite')) OR
     pg_catalog.to_regprocedure('moved.demo_event()') IS NOT NULL THEN
    RAISE EXCEPTION 'DROP EXTENSION retained owned event objects';
  END IF;
END $check$;
ROLLBACK;
DO $check$ BEGIN
  IF (SELECT count(*) FROM pg_catalog.pg_event_trigger
      WHERE evtfoid='moved.demo_event()'::regprocedure) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'rollback did not restore demo bindings for the postscript';
  END IF;
END $check$;
\echo SQL4D events install, filters, native events, in_extension, relocation, privileges and drop passed
SELECT current_setting('server_version_num')::integer >= 170000 AS sql4d_login_supported \gset
\if :sql4d_login_supported
\ir login.sql
\else
DO $check$ BEGIN
  IF EXISTS (SELECT FROM pg_catalog.pg_available_extensions WHERE name='demo_login') OR
     EXISTS (SELECT FROM pg_catalog.pg_event_trigger WHERE evtevent='login') THEN
    RAISE EXCEPTION 'login fixture must be absent on PG15/16';
  END IF;
END $check$;
\echo PG15/16: login binding rejected by SDK and live login test skipped
\endif
\else
CREATE FUNCTION pg_temp.sql4d_events(ns text) RETURNS void LANGUAGE plpgsql AS $events$
DECLARE
  handler oid := pg_catalog.to_regprocedure(pg_catalog.format('%I.demo_event()', ns));
  ext oid := (SELECT oid FROM pg_catalog.pg_extension WHERE extname='demo');
  expected record;
  binding oid;
  counts bigint[];
  observed bigint;
BEGIN
  IF handler IS NULL OR ext IS NULL THEN RAISE EXCEPTION 'missing demo event function or extension'; END IF;
  FOR expected IN SELECT * FROM (VALUES
    ('pgzx_demo_start','ddl_command_start',ARRAY['CREATE TABLE','ALTER TABLE']),
    ('pgzx_demo_end','ddl_command_end',ARRAY['CREATE TABLE','ALTER TABLE','CREATE TYPE']),
    ('pgzx_demo_drop','sql_drop',ARRAY['DROP TABLE']),
    ('pgzx_demo_rewrite','table_rewrite',ARRAY['ALTER TABLE'])
  ) AS v(name,event,tags) LOOP
    SELECT e.oid INTO binding FROM pg_catalog.pg_event_trigger e
    WHERE e.evtname=expected.name AND e.evtevent=expected.event AND e.evtfoid=handler AND e.evtenabled='O'
      AND e.evttags @> expected.tags AND e.evttags <@ expected.tags;
    IF binding IS NULL OR NOT EXISTS (
      SELECT FROM pg_catalog.pg_depend WHERE classid='pg_catalog.pg_event_trigger'::regclass AND objid=binding
        AND refclassid='pg_catalog.pg_extension'::regclass AND refobjid=ext AND deptype='e'
    ) THEN RAISE EXCEPTION 'incorrect event identity, filter or extension membership: %', expected.name; END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_catalog.pg_event_trigger WHERE evtfoid=handler) IS DISTINCT FROM 4 OR
     EXISTS (SELECT FROM pg_catalog.pg_event_trigger WHERE evtevent='login') OR
     EXISTS (SELECT FROM pg_catalog.pg_event_trigger WHERE evtfoid=ANY(ARRAY[
       pg_catalog.to_regprocedure(pg_catalog.format('%I.demo_event_unbound()', ns)),
       pg_catalog.to_regprocedure(pg_catalog.format('%I.login_event()', ns))]::oid[])) THEN
    RAISE EXCEPTION 'function-only declaration activated or multiply bound handler differs';
  END IF;
  FOR expected IN SELECT * FROM (VALUES ('demo_event','demo_event'),
    ('demo_event_unbound','demo_event_unbound'),('login_event','demo_login_event')) v(name,symbol) LOOP
    IF (SELECT p.prokind='f' AND p.pronargs=0 AND p.prorettype='pg_catalog.event_trigger'::regtype
               AND NOT p.proretset AND NOT p.prosecdef AND p.provolatile='v' AND p.proparallel='u'
               AND p.prosrc=expected.symbol AND l.lanname='c'
        FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON l.oid=p.prolang
        WHERE p.oid=pg_catalog.to_regprocedure(pg_catalog.format('%I.%I()', ns, expected.name))) IS DISTINCT FROM true OR
       NOT EXISTS (SELECT FROM pg_catalog.pg_depend
         WHERE classid='pg_catalog.pg_proc'::regclass
           AND objid=pg_catalog.to_regprocedure(pg_catalog.format('%I.%I()', ns, expected.name))
           AND refclassid='pg_catalog.pg_extension'::regclass AND refobjid=ext AND deptype='e') THEN
      RAISE EXCEPTION 'event function kind, signature, symbol or membership differs: %', expected.name;
    END IF;
  END LOOP;
  EXECUTE pg_catalog.format('SELECT %I.event_arm(true)', ns);
  EXECUTE pg_catalog.format('CREATE TABLE %I.sql4d_event(v integer)', ns);
  EXECUTE pg_catalog.format('SELECT ARRAY[%1$I.event_count(0),%1$I.event_count(1),%1$I.event_count(2),%1$I.event_count(3),%1$I.event_count(4)]', ns) INTO counts;
  IF counts IS DISTINCT FROM ARRAY[1,1,0,0,0]::bigint[] THEN RAISE EXCEPTION 'matching CREATE TABLE receipt: %', counts; END IF;
  EXECUTE pg_catalog.format('CREATE VIEW %I.sql4d_ignored AS SELECT 1 AS v', ns);
  EXECUTE pg_catalog.format('DROP VIEW %I.sql4d_ignored', ns);
  EXECUTE pg_catalog.format('SELECT ARRAY[%1$I.event_count(0),%1$I.event_count(1),%1$I.event_count(2),%1$I.event_count(3),%1$I.event_count(4)]', ns) INTO counts;
  IF counts IS DISTINCT FROM ARRAY[1,1,0,0,0]::bigint[] THEN RAISE EXCEPTION 'nonmatching view bypassed filters: %', counts; END IF;
  EXECUTE pg_catalog.format('ALTER TABLE %I.sql4d_event ADD COLUMN extra integer', ns);
  EXECUTE pg_catalog.format('SELECT %I.event_count(3)', ns) INTO observed;
  IF observed IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'non-rewriting ALTER fired table_rewrite'; END IF;
  EXECUTE pg_catalog.format('INSERT INTO %I.sql4d_event VALUES (7,3)', ns);
  EXECUTE pg_catalog.format('ALTER TABLE %I.sql4d_event ALTER COLUMN v TYPE bigint USING v::bigint', ns);
  EXECUTE pg_catalog.format('SELECT %I.event_count(5)', ns) INTO observed;
  IF observed IS DISTINCT FROM pg_catalog.to_regclass(pg_catalog.format('%I.sql4d_event', ns))::oid::bigint THEN
    RAISE EXCEPTION 'rewrite OID differs';
  END IF;
  EXECUTE pg_catalog.format('DROP TABLE %I.sql4d_event', ns);
  -- This generated enum is installed while the CREATE TYPE handler is active.
  EXECUTE pg_catalog.format('CREATE EXTENSION demo_events_extension SCHEMA %I', ns);
  EXECUTE pg_catalog.format('SELECT ARRAY[%1$I.event_count(0),%1$I.event_count(1),%1$I.event_count(2),%1$I.event_count(3),%1$I.event_count(4)]', ns) INTO counts;
  IF counts IS DISTINCT FROM ARRAY[3,4,1,1,1]::bigint[] THEN RAISE EXCEPTION 'native drop/rewrite/in_extension receipt: %', counts; END IF;
  EXECUTE 'DROP EXTENSION demo_events_extension';
  EXECUTE pg_catalog.format('SELECT %I.event_arm(false)', ns);
END $events$;
SELECT pg_temp.sql4d_events('chosen"schema');
\endif
