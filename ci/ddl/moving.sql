-- The combined aggregate is pure; backend-local instrumentation stays UNSAFE.
DO $check$ BEGIN
  IF (SELECT aggtransfn='moved.int84mi(bigint,integer)'::regprocedure AND
             aggfinalfn='moved.demo_window_final(bigint)'::regprocedure AND
             aggcombinefn='moved.demo_window_combine(bigint,bigint)'::regprocedure AND
             aggmtransfn='moved.demo_window_enter(internal,integer)'::regprocedure AND
             aggminvtransfn='moved.demo_window_leave(internal,integer)'::regprocedure AND
             aggmfinalfn='moved.demo_window_result(internal)'::regprocedure AND
             aggtranstype='bigint'::regtype AND aggmtranstype='internal'::regtype AND
             agginitval IS NULL AND aggminitval IS NULL AND aggserialfn=0 AND aggdeserialfn=0 AND
             aggfinalmodify='r' AND aggmfinalmodify='r'
      FROM pg_aggregate WHERE aggfnoid='moved.window_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     EXISTS (SELECT FROM pg_proc WHERE pronamespace='moved'::regnamespace AND
       proname IN ('int84mi','demo_window_final','demo_window_combine','demo_window_enter','demo_window_leave','demo_window_result') AND proisstrict) OR
     (SELECT proparallel='s' FROM pg_proc WHERE oid='moved.window_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT proparallel='u' FROM pg_proc WHERE oid='moved.counted_window_sum(integer)'::regprocedure) IS DISTINCT FROM true OR
     (SELECT proparallel='u' AND provolatile='v' FROM pg_proc WHERE oid='moved.inverse_calls()'::regprocedure) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'relocated moving support OIDs or policies differ';
  END IF;
END $check$;
BEGIN;
SET LOCAL max_parallel_workers_per_gather=2;
SET LOCAL min_parallel_table_scan_size=0;
SET LOCAL parallel_setup_cost=0;
SET LOCAL parallel_tuple_cost=0;
SET LOCAL parallel_leader_participation=off;
SELECT 1 / (count(*)=14 AND bool_and(p.g IS NOT NULL AND b.g IS NOT NULL AND p.actual IS NOT DISTINCT FROM b.expected))::int
  FROM (SELECT g, moved.window_sum(x) AS actual FROM moved.parallel_input GROUP BY g) p
  FULL JOIN moved.baseline_groups b USING(g);
DO $check$ DECLARE plan jsonb; workers jsonb; before_calls bigint; inverse_delta bigint; BEGIN
  EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, FORMAT JSON)
    SELECT g, moved.window_sum(x) FROM moved.parallel_input GROUP BY g' INTO plan;
  IF (jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate" && @."Partial Mode" == "Partial")') AND
      jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate" && @."Partial Mode" == "Finalize")') AND
      jsonb_path_exists(plan, '$.** ? ((@."Node Type" == "Gather" || @."Node Type" == "Gather Merge") && @."Workers Launched" > 0)')) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'missing actual combined partial/final workers: %',plan;
  END IF;
  workers := jsonb_path_query_first(plan,'$.**."Workers Launched"');
  -- Counter deltas are observed only in this separate serial window query.
  PERFORM set_config('max_parallel_workers_per_gather','0',true);
  before_calls := moved.inverse_calls();
  IF EXISTS (
    WITH input AS (SELECT i, CASE WHEN i%7<>0 THEN i END AS x FROM generate_series(1,100) i),
    actual AS (SELECT i, moved.window_sum(x) OVER w AS pure,
                        moved.counted_window_sum(x) OVER w AS counted
               FROM input WINDOW w AS (ORDER BY i ROWS BETWEEN 3 PRECEDING AND CURRENT ROW))
    SELECT FROM actual a WHERE a.pure IS DISTINCT FROM (SELECT sum(x) FROM input b WHERE b.i BETWEEN a.i-3 AND a.i)
       OR a.counted IS DISTINCT FROM (SELECT sum(x) FROM input b WHERE b.i BETWEEN a.i-3 AND a.i)
  ) THEN RAISE EXCEPTION 'installed sliding result differs from full recomputation'; END IF;
  inverse_delta := moved.inverse_calls()-before_calls;
  IF inverse_delta<=0 THEN RAISE EXCEPTION 'installed inverse was never invoked'; END IF;
  RAISE INFO 'SQL4C workers=% inverse_calls=% aggregate=window_sum partial=Partial final=Finalize',workers,inverse_delta;
END $check$;
COMMIT;
