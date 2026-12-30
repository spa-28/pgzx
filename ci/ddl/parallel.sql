-- Real regular-table partial aggregation, never a parallel scan alone.
DO $check$ BEGIN
  IF (SELECT aggtransfn='moved.int84pl(bigint,integer)'::regprocedure AND
             aggcombinefn='moved.int8pl(bigint,bigint)'::regprocedure AND
             aggfinalfn='moved.demo_parallel_final(bigint)'::regprocedure AND
             aggserialfn=0 AND aggdeserialfn=0
      FROM pg_aggregate WHERE aggfnoid='moved.my_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT aggtransfn='moved.demo_managed_step(internal,integer)'::regprocedure AND
             aggcombinefn='moved.demo_managed_combine(internal,internal)'::regprocedure AND
             aggfinalfn='moved.demo_managed_final(internal)'::regprocedure AND
             aggserialfn='moved.demo_managed_serial(internal)'::regprocedure AND
             aggdeserialfn='moved.demo_managed_deserial(bytea,internal)'::regprocedure
      FROM pg_aggregate WHERE aggfnoid='moved.managed_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT aggtranstype='text'::regtype AND aggserialfn=0 AND aggdeserialfn=0
      FROM pg_aggregate WHERE aggfnoid='moved.reference_sum(integer)'::regprocedure) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'relocated parallel support OIDs differ';
  END IF;
  IF EXISTS (SELECT FROM pg_proc WHERE oid IN ('moved.my_sum(integer)'::regprocedure,
       'moved.reference_sum(integer)'::regprocedure,'moved.managed_sum(integer)'::regprocedure) AND proparallel<>'s') OR
     EXISTS (SELECT FROM pg_proc WHERE pronamespace='moved'::regnamespace AND
       proname IN ('demo_managed_step','demo_managed_combine','demo_managed_final') AND proisstrict) OR
     EXISTS (SELECT FROM pg_proc WHERE pronamespace='moved'::regnamespace AND
       proname IN ('demo_managed_serial','demo_managed_deserial') AND NOT proisstrict) THEN
    RAISE EXCEPTION 'aggregate parallel/NULL policies differ';
  END IF;
END $check$;
CREATE TABLE moved.parallel_input WITH (parallel_workers=2) AS
  SELECT i%13 AS g, CASE WHEN i%7<>0 THEN i END AS x FROM generate_series(1,100000) i;
-- Divert existing NULLs without changing the fixed total or mixed groups.
UPDATE moved.parallel_input SET g=13 WHERE g=0 AND x IS NULL;
ANALYZE moved.parallel_input;
SET max_parallel_workers_per_gather=0;
CREATE TABLE moved.baseline AS SELECT moved.my_sum(x) AS s FROM moved.parallel_input;
CREATE TABLE moved.baseline_groups AS
  SELECT g, sum(x) AS expected, moved.my_sum(x) AS s,
         moved.reference_sum(x) AS r, moved.managed_sum(x) AS m
  FROM moved.parallel_input GROUP BY g;
SELECT 1 / ((SELECT s FROM moved.baseline) IS NOT DISTINCT FROM 4285785715::bigint)::int;
SELECT 1 / (bool_and(s IS NOT DISTINCT FROM expected AND r IS NOT DISTINCT FROM expected AND m IS NOT DISTINCT FROM expected))::int
  FROM moved.baseline_groups;
SELECT 1 / ((SELECT expected IS NULL AND s IS NULL AND r IS NULL AND m IS NULL
  FROM moved.baseline_groups WHERE g=13) IS TRUE)::int;
SELECT 1 / ((moved.my_sum(x) IS NULL AND moved.reference_sum(x) IS NULL AND moved.managed_sum(x) IS NULL))::int
  FROM moved.parallel_input WHERE false;
SELECT 1 / ((moved.my_sum(x) IS NULL AND moved.reference_sum(x) IS NULL AND moved.managed_sum(x) IS NULL))::int
  FROM (VALUES(NULL::integer),(NULL::integer)) t(x);
-- Before workers run no leader-side deserializer can have executed.
SELECT 1 / (NOT moved.transport_receipt())::int;
SET max_parallel_workers_per_gather=2;
SET min_parallel_table_scan_size=0;
SET parallel_setup_cost=0;
SET parallel_tuple_cost=0;
SET parallel_leader_participation=off;
SELECT 1 / ((SELECT moved.my_sum(x) FROM moved.parallel_input) IS NOT DISTINCT FROM (SELECT s FROM moved.baseline))::int;
SELECT 1 / ((moved.reference_sum(x) IS NOT DISTINCT FROM 4285785715::bigint AND
             moved.managed_sum(x) IS NOT DISTINCT FROM 4285785715::bigint))::int FROM moved.parallel_input;
CREATE TABLE moved.parallel_groups AS
  SELECT g, moved.my_sum(x) AS s, moved.reference_sum(x) AS r, moved.managed_sum(x) AS m
  FROM moved.parallel_input GROUP BY g;
SELECT 1 / (count(*)=14 AND bool_and(p.g IS NOT NULL AND b.g IS NOT NULL AND p.s IS NOT DISTINCT FROM b.expected AND
  p.r IS NOT DISTINCT FROM b.expected AND p.m IS NOT DISTINCT FROM b.expected))::int
  FROM moved.parallel_groups p FULL JOIN moved.baseline_groups b USING(g);
-- The marker originates only in serial; deserial and borrowed-right combine
-- must both execute in this client backend, not merely be present in DDL.
SELECT 1 / moved.transport_receipt()::int;
DO $check$ DECLARE plan jsonb; aggregate_name text; grouped boolean; workers jsonb; BEGIN
  FOREACH aggregate_name IN ARRAY ARRAY['my_sum','reference_sum','managed_sum'] LOOP
    FOREACH grouped IN ARRAY ARRAY[false,true] LOOP
      EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, FORMAT JSON) SELECT ' ||
        CASE WHEN grouped THEN 'g, ' ELSE '' END || 'moved.' || quote_ident(aggregate_name) ||
        '(x) FROM moved.parallel_input' || CASE WHEN grouped THEN ' GROUP BY g' ELSE '' END INTO plan;
      IF (jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate" && @."Partial Mode" == "Partial")') AND
          jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate" && @."Partial Mode" == "Finalize")') AND
          jsonb_path_exists(plan, '$.** ? ((@."Node Type" == "Gather" || @."Node Type" == "Gather Merge") && @."Workers Launched" > 0)')) IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'missing actual partial/final workers for %, grouped=%: %',aggregate_name,grouped,plan;
      END IF;
      workers := jsonb_path_query_first(plan,'$.**."Workers Launched"');
      RAISE INFO 'SQL4B workers=% aggregate=% grouped=% partial=Partial final=Finalize',workers,aggregate_name,grouped;
    END LOOP;
  END LOOP;
END $check$;
-- Repeat after temporary resets. The memory check allows one 32 KiB payload
-- per nonempty key plus a fixed margin, including shared hash contexts.
SELECT 1 / ((moved.my_sum(x) IS NOT DISTINCT FROM 4285785715::bigint AND
             moved.reference_sum(x) IS NOT DISTINCT FROM 4285785715::bigint AND
             moved.managed_sum(x) IS NOT DISTINCT FROM 4285785715::bigint))::int FROM moved.parallel_input;
SELECT 1 / (moved.my_sum(x) IS NULL AND moved.reference_sum(x) IS NULL AND moved.managed_sum(x) IS NULL)::int
  FROM moved.parallel_input WHERE false;
SELECT 1 / (moved.my_sum(x) IS NULL AND moved.reference_sum(x) IS NULL AND moved.managed_sum(x) IS NULL)::int
  FROM (VALUES(NULL::integer),(NULL::integer)) t(x);
RESET max_parallel_workers_per_gather;
RESET min_parallel_table_scan_size;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET parallel_leader_participation;
