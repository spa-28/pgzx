\set ON_ERROR_STOP on
\set sql4d_disposable ''
\getenv sql4d_disposable PGZX_TEST_DISPOSABLE
SELECT :'sql4d_disposable' = '1' AS sql4d_disposable_ok \gset
\if :sql4d_disposable_ok
\else
DO $check$ BEGIN RAISE EXCEPTION 'event fixtures require PGZX_TEST_DISPOSABLE=1'; END $check$;
\endif
-- Every assertion exercises installed catalog identities or native callbacks.
SET search_path = pg_catalog;
CREATE TEMP TABLE original_path AS SELECT current_setting('search_path') AS path;
CREATE SCHEMA "chosen""schema";
CREATE SCHEMA moved;
CREATE SCHEMA decoy;
CREATE TYPE decoy.mood AS ENUM ('ok');
CREATE FUNCTION decoy.demo_event() RETURNS event_trigger LANGUAGE plpgsql
AS $decoy$ BEGIN RAISE EXCEPTION 'decoy event handler activated'; END $decoy$;
DO $check$ BEGIN
  BEGIN
    CREATE EXTENSION fix5_text SCHEMA "chosen""schema";
    RAISE EXCEPTION 'missing text collision rejection';
  EXCEPTION WHEN duplicate_object THEN
    IF SQLERRM NOT LIKE 'pgzx.sql.ddl:%pg_catalog%' THEN RAISE; END IF;
    RAISE NOTICE 'PASS CREATE EXTENSION text collision rejected explicitly';
  END;
  BEGIN
    CREATE EXTENSION fix5_point SCHEMA "chosen""schema";
    RAISE EXCEPTION 'missing unsupported point collision rejection';
  EXCEPTION WHEN duplicate_object THEN
    IF SQLERRM NOT LIKE 'pgzx.sql.ddl:%pg_catalog%' THEN RAISE; END IF;
    RAISE NOTICE 'PASS CREATE EXTENSION unsupported point collision rejected explicitly';
  END;
  BEGIN
    CREATE EXTENSION fix5_base SCHEMA "chosen""schema";
    RAISE EXCEPTION 'missing base-type collision rejection';
  EXCEPTION WHEN duplicate_object THEN
    IF SQLERRM NOT LIKE 'pgzx.sql.ddl:%pg_catalog%' THEN RAISE; END IF;
    RAISE NOTICE 'PASS CREATE EXTENSION base collision rejected before shell or I/O';
  END;
  IF EXISTS (SELECT FROM pg_extension WHERE extname IN ('fix5_text','fix5_point','fix5_base')) OR
     EXISTS (SELECT FROM pg_type WHERE typnamespace='"chosen""schema"'::regnamespace) OR
     EXISTS (SELECT FROM pg_proc WHERE pronamespace='"chosen""schema"'::regnamespace) THEN
    RAISE EXCEPTION 'collision rejection left installed objects';
  END IF;
END $check$;
CREATE EXTENSION demo SCHEMA "chosen""schema";
DO $check$ BEGIN
  IF (SELECT e.evtfoid=pg_catalog.to_regprocedure('"chosen""schema".demo_event()')
        FROM pg_catalog.pg_event_trigger e WHERE e.evtname='pgzx_demo_end') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'missing or incorrect event binding';
  END IF;
END $check$;
DO $check$ BEGIN
  IF (SELECT p.proargtypes[0]=t.oid AND p.prorettype=t.oid FROM pg_proc p
          JOIN pg_type t ON t.typnamespace=p.pronamespace AND t.typname='mood'
          WHERE p.pronamespace='"chosen""schema"'::regnamespace AND p.proname='echo' AND p.proargtypes[0]=t.oid) IS DISTINCT FROM true OR
     (SELECT count(*) FROM pg_proc WHERE pronamespace='"chosen""schema"'::regnamespace AND proname='echo') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'installed scalar argument/result OID or overload count differs';
  END IF;
  IF (SELECT typinput = '"chosen""schema".int4in(cstring)'::regprocedure AND
             typoutput = '"chosen""schema".int4out("chosen""schema".token)'::regprocedure
      FROM pg_type WHERE oid = '"chosen""schema".token'::regtype) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'base type bound to the wrong input or output function';
  END IF;
  IF "chosen""schema".echo('ok'::"chosen""schema".mood)::text IS DISTINCT FROM 'ok' OR
     "chosen""schema".echo(42) IS DISTINCT FROM 42 OR '7'::"chosen""schema".token::text IS DISTINCT FROM '7' THEN
    RAISE EXCEPTION 'native named callback/base I/O/overload invocation failed';
  END IF;
  IF pg_typeof((NULL::"chosen""schema".fix5_row).mood)::oid IS DISTINCT FROM '"chosen""schema".mood'::regtype::oid OR
     pg_typeof((NULL::"chosen""schema".fix5_row).moods)::oid IS DISTINCT FROM '"chosen""schema".mood[]'::regtype::oid OR
     pg_typeof((NULL::"chosen""schema".fix5_row).builtin_text)::oid IS DISTINCT FROM 'pg_catalog.text'::regtype::oid OR
     pg_typeof((NULL::"chosen""schema".fix5_row).builtin_uuid)::oid IS DISTINCT FROM 'pg_catalog.uuid'::regtype::oid OR
     pg_typeof((NULL::"chosen""schema".nested).row)::oid IS DISTINCT FROM '"chosen""schema".fix5_row'::regtype::oid OR
     pg_typeof((NULL::"chosen""schema".nested).token)::oid IS DISTINCT FROM '"chosen""schema".token'::regtype::oid THEN
    RAISE EXCEPTION 'nested/composite local/array/builtin field OIDs differ';
  END IF;
  IF (SELECT "chosen""schema".ddl_initialized(x)=17 AND "chosen""schema".ddl_zero(*)=13 AND
                 "chosen""schema".ddl_matched(x::bigint)=7 FROM (VALUES (3),(NULL),(4)) t(x)) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'STRICT aggregate initialization or native callback failed';
  END IF;
  IF (SELECT "chosen""schema".ddl_initialized(x)=10 AND "chosen""schema".ddl_zero(*)=10 AND
                 "chosen""schema".ddl_matched(x::bigint) IS NULL FROM (SELECT 1 x WHERE false) t) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'STRICT aggregate empty input failed';
  END IF;
  IF (SELECT aggtransfn = '"chosen""schema".int8mi(bigint,bigint)'::regprocedure AND
             aggfinalfn = '"chosen""schema".int8um(bigint)'::regprocedure
      FROM pg_aggregate WHERE aggfnoid = '"chosen""schema".ddl_collision(bigint)'::regprocedure) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'aggregate bound to the wrong transition or final function';
  END IF;
  IF (SELECT "chosen""schema".ddl_collision(x ORDER BY ord) FROM (VALUES (1,10::bigint),(2,3::bigint)) t(ord,x)) IS DISTINCT FROM 13 THEN
    RAISE EXCEPTION 'aggregate did not add and return the state';
  END IF;
  IF (SELECT sum(x) FROM "chosen""schema".series(4) x) IS DISTINCT FROM 6 THEN
    RAISE EXCEPTION 'generated SRF failed';
  END IF;
  IF (SELECT array_agg(x ORDER BY x) FROM "chosen""schema".stream_series(4) x) IS DISTINCT FROM ARRAY[0,1,2,3] OR
     (SELECT count(*) FROM "chosen""schema".stream_series(NULL)) IS DISTINCT FROM 0 OR
     (SELECT proisstrict AND proretset AND provolatile='v' AND proparallel='u' FROM pg_proc
      WHERE oid='"chosen""schema".stream_series(integer)'::regprocedure) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'generated streaming scalar/STRICT/default policies failed';
  END IF;
  IF (SELECT number=7 AND mood::text='ok' AND "odd""field" IS NULL
      FROM "chosen""schema".stream_table('ok'::"chosen""schema".mood)) IS DISTINCT FROM true OR
     (SELECT v FROM "chosen""schema".stream_named(ROW('ok',ARRAY['sad',NULL]::"chosen""schema".mood[],
        'stream','00000000-0000-0000-0000-000000000001')::"chosen""schema".fix5_row) v)
       IS DISTINCT FROM ROW('ok',ARRAY['sad',NULL]::"chosen""schema".mood[],
        'stream','00000000-0000-0000-0000-000000000001')::"chosen""schema".fix5_row THEN
    RAISE EXCEPTION 'generated streaming TABLE/named composite failed';
  END IF;
  IF current_setting('search_path') IS DISTINCT FROM (SELECT path FROM original_path) THEN
    RAISE EXCEPTION 'generated installation changed search_path';
  END IF;
  IF (SELECT aggtransfn='"chosen""schema".int84pl(bigint,integer)'::regprocedure AND
             aggcombinefn='"chosen""schema".int8pl(bigint,bigint)'::regprocedure AND
             aggfinalfn='"chosen""schema".demo_parallel_final(bigint)'::regprocedure AND
             aggserialfn=0 AND aggdeserialfn=0 AND aggtranstype='bigint'::regtype
      FROM pg_aggregate WHERE aggfnoid='"chosen""schema".my_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT aggtransfn='"chosen""schema".demo_managed_step(internal,integer)'::regprocedure AND
             aggcombinefn='"chosen""schema".demo_managed_combine(internal,internal)'::regprocedure AND
             aggfinalfn='"chosen""schema".demo_managed_final(internal)'::regprocedure AND
             aggserialfn='"chosen""schema".demo_managed_serial(internal)'::regprocedure AND
             aggdeserialfn='"chosen""schema".demo_managed_deserial(bytea,internal)'::regprocedure AND
             aggtranstype='internal'::regtype
      FROM pg_aggregate WHERE aggfnoid='"chosen""schema".managed_sum(integer)'::regprocedure) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'parallel aggregate support OIDs differ in quoted install schema';
  END IF;
  IF (SELECT "chosen""schema".my_sum(x)=7 AND "chosen""schema".managed_sum(x)=7 AND
             "chosen""schema".reference_sum(x)=7 FROM (VALUES(3),(NULL),(4)) t(x)) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'parallel aggregate native registration failed before relocation';
  END IF;
  IF (SELECT aggtransfn='"chosen""schema".int84mi(bigint,integer)'::regprocedure AND
             aggfinalfn='"chosen""schema".demo_window_final(bigint)'::regprocedure AND
             aggcombinefn='"chosen""schema".demo_window_combine(bigint,bigint)'::regprocedure AND
             aggmtransfn='"chosen""schema".demo_window_enter(internal,integer)'::regprocedure AND
             aggminvtransfn='"chosen""schema".demo_window_leave(internal,integer)'::regprocedure AND
             aggmfinalfn='"chosen""schema".demo_window_result(internal)'::regprocedure AND
             aggtranstype='bigint'::regtype AND aggmtranstype='internal'::regtype AND
             agginitval IS NULL AND aggminitval IS NULL AND aggserialfn=0 AND aggdeserialfn=0 AND
             aggfinalmodify='r' AND aggmfinalmodify='r'
      FROM pg_aggregate WHERE aggfnoid='"chosen""schema".window_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     EXISTS (SELECT FROM pg_proc WHERE pronamespace='"chosen""schema"'::regnamespace AND
       proname IN ('int84mi','demo_window_final','demo_window_combine','demo_window_enter','demo_window_leave','demo_window_result') AND proisstrict) OR
     (SELECT proparallel='s' FROM pg_proc WHERE oid='"chosen""schema".window_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT "chosen""schema".window_sum(x) FROM (VALUES(3),(NULL),(4)) t(x)) IS DISTINCT FROM 7 THEN
    RAISE EXCEPTION 'moving aggregate install identity, strictness or native registration failed';
  END IF;
  RAISE NOTICE 'PASS generated install: quoted schema, exact OIDs, overloads, enum/base/STRICT/SRF calls';
END $check$;
\set sql4d_after_move false
\ir events.sql
-- Decoy named objects cannot redirect native identity resolution.
SET search_path = decoy, pg_catalog;
DO $check$ DECLARE result "chosen""schema".nested; BEGIN
  IF "chosen""schema".echo_array(ARRAY['ok',NULL,'sad']::"chosen""schema".mood[])::text IS DISTINCT FROM '{ok,NULL,sad}' THEN
    RAISE EXCEPTION 'named array callback failed under changed search_path';
  END IF;
  result := "chosen""schema".echo_nested(ROW(
    ROW('ok',ARRAY['sad',NULL]::"chosen""schema".mood[],'hello','00000000-0000-0000-0000-000000000001')::"chosen""schema".fix5_row,
    '7'::"chosen""schema".token)::"chosen""schema".nested);
  IF (result.row).mood::text IS DISTINCT FROM 'ok' OR (result.row).moods::text IS DISTINCT FROM '{sad,NULL}' OR result.token::text IS DISTINCT FROM '7' THEN
    RAISE EXCEPTION 'nested composite native roundtrip failed';
  END IF;
END $check$;
ALTER EXTENSION demo SET SCHEMA moved;
DO $check$ BEGIN
  IF moved.echo('sad'::moved.mood)::text IS DISTINCT FROM 'sad' OR moved.echo(42) IS DISTINCT FROM 42 OR '7'::moved.token::text IS DISTINCT FROM '7' OR
     (SELECT typinput = 'moved.int4in(cstring)'::regprocedure AND typoutput = 'moved.int4out(moved.token)'::regprocedure
      FROM pg_type WHERE oid = 'moved.token'::regtype) IS DISTINCT FROM true OR
     pg_typeof((NULL::moved.fix5_row).moods)::oid IS DISTINCT FROM 'moved.mood[]'::regtype::oid OR
     moved.echo_array(ARRAY['ok',NULL]::moved.mood[])::text IS DISTINCT FROM '{ok,NULL}' OR
     (SELECT moved.ddl_matched(x::bigint) FROM (VALUES(3),(4)) t(x)) IS DISTINCT FROM 7 OR
     (SELECT aggtransfn = 'moved.int8mi(bigint,bigint)'::regprocedure AND aggfinalfn = 'moved.int8um(bigint)'::regprocedure
      FROM pg_aggregate WHERE aggfnoid = 'moved.ddl_collision(bigint)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT moved.ddl_collision(x ORDER BY ord) FROM (VALUES (1,10::bigint),(2,3::bigint)) t(ord,x)) IS DISTINCT FROM 13 OR
     current_setting('search_path') IS DISTINCT FROM 'decoy, pg_catalog' THEN
    RAISE EXCEPTION 'relocation broke qualified native resolution, dependencies or search_path';
  END IF;
  IF (SELECT array_agg(x ORDER BY x) FROM moved.stream_series(4) x) IS DISTINCT FROM ARRAY[0,1,2,3] OR
     (SELECT count(*) FROM moved.stream_series(NULL)) IS DISTINCT FROM 0 OR
     (SELECT number=7 AND mood::text='sad' AND "odd""field" IS NULL
      FROM moved.stream_table('sad'::moved.mood)) IS DISTINCT FROM true OR
     (SELECT v FROM moved.stream_named(ROW('sad',ARRAY['ok',NULL]::moved.mood[],
        'moved stream','00000000-0000-0000-0000-000000000002')::moved.fix5_row) v)
       IS DISTINCT FROM ROW('sad',ARRAY['ok',NULL]::moved.mood[],
        'moved stream','00000000-0000-0000-0000-000000000002')::moved.fix5_row THEN
    RAISE EXCEPTION 'relocation broke streaming scalar/TABLE/named composite';
  END IF;
  RAISE NOTICE 'PASS ALTER EXTENSION SET SCHEMA: native OID resolution and invocation remain correct';
END $check$;
\ir parallel.sql
\ir moving.sql
\set sql4d_after_move true
\ir events.sql
