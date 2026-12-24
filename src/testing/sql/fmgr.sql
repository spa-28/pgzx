CREATE FUNCTION pgzx_test_fmgr_mixed(integer, boolean, text)
RETURNS text
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_mixed'
LANGUAGE C;

CREATE FUNCTION pgzx_test_fmgr_required(integer)
RETURNS integer
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_required'
LANGUAGE C;

CREATE FUNCTION pgzx_test_fmgr_optional_legacy(integer)
RETURNS integer
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_optional_legacy'
LANGUAGE C;

CREATE FUNCTION pgzx_test_fmgr_char_round_trip("char")
RETURNS "char"
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_char_round_trip'
LANGUAGE C;

CREATE FUNCTION pgzx_test_fmgr_name_round_trip(name)
RETURNS name
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_name_round_trip'
LANGUAGE C;

CREATE FUNCTION pgzx_test_fmgr_missing(integer)
RETURNS text
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_mixed'
LANGUAGE C;

SELECT pgzx_test_fmgr_mixed(42, true, 'zig') AS mixed;
SELECT pgzx_test_fmgr_mixed(7, true, NULL) AS optional_null;
SELECT pgzx_test_fmgr_mixed(1, false, 'ignored') IS NULL AS nullable_return;
SELECT pgzx_test_fmgr_required(-42) AS required;
SELECT pgzx_test_fmgr_optional_legacy(0) AS legacy_value,
       pgzx_test_fmgr_optional_legacy(NULL) IS NULL AS legacy_null;
SELECT pgzx_test_fmgr_char_round_trip('Z'::"char") AS char_round_trip;
SELECT pgzx_test_fmgr_name_round_trip('zig_name'::name) AS name_round_trip;

DO $$
BEGIN
    PERFORM pgzx_test_fmgr_required(NULL);
    RAISE EXCEPTION 'expected non-optional NULL to fail' USING ERRCODE = 'P0001';
EXCEPTION
    WHEN SQLSTATE 'XX000' THEN
        IF SQLERRM IS DISTINCT FROM 'Unexpected error: UnexpectedNullValue' THEN
            RAISE;
        END IF;
END
$$;

DO $$
BEGIN
    PERFORM pgzx_test_fmgr_missing(1);
    RAISE EXCEPTION 'expected missing argument to fail' USING ERRCODE = 'P0001';
EXCEPTION
    WHEN SQLSTATE 'XX000' THEN
        IF SQLERRM IS DISTINCT FROM 'Unexpected error: NotEnoughArguments' THEN
            RAISE;
        END IF;
END
$$;

BEGIN;
CREATE FUNCTION pgzx_sql_raise(boolean) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
CREATE FUNCTION pgzx_sql_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
DO $$
DECLARE flag boolean;
BEGIN
  FOREACH flag IN ARRAY ARRAY[false,true] LOOP
    BEGIN
      PERFORM pgzx_sql_raise(flag);
      RAISE EXCEPTION 'expected division by zero';
    EXCEPTION WHEN SQLSTATE '22012' THEN NULL;
    END;
    IF pgzx_sql_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'skipped Zig defer'; END IF;
  END LOOP;
END $$;
ROLLBACK;

-- JSON_VALUE passes a JsonReturning node, not an expression, to the type input function.
BEGIN;
SET LOCAL client_min_messages = warning;
CREATE TYPE pgzx_probe;
CREATE FUNCTION pgzx_probe_in(cstring) RETURNS pgzx_probe
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_probe_in' LANGUAGE C IMMUTABLE STRICT;
CREATE FUNCTION pgzx_probe_out(pgzx_probe) RETURNS cstring
AS '$libdir/pgzx_unit', 'pgzx_test_fmgr_probe_out' LANGUAGE C IMMUTABLE STRICT;
CREATE TYPE pgzx_probe (INPUT = pgzx_probe_in, OUTPUT = pgzx_probe_out, INTERNALLENGTH = 4, PASSEDBYVALUE);
SELECT '42'::pgzx_probe AS direct;
SELECT :SERVER_VERSION_NUM >= 170000 AS has_json_value \gset
\if :has_json_value
DO $$
BEGIN
    IF JSON_VALUE('{"x":"42"}'::jsonb, '$.x' RETURNING pgzx_probe ERROR ON ERROR)::text IS DISTINCT FROM '42' THEN
        RAISE EXCEPTION 'unexpected JSON_VALUE result';
    END IF;
END
$$;
\endif
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_echo_text(text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_bad_text() RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_bad_encoding() RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_required_text(text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_wrong_arg(integer) RETURNS text AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C;
CREATE FUNCTION pgzx_wrong_strict(text) RETURNS text AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C STRICT;
CREATE DOMAIN pgzx_nonempty AS text CHECK (VALUE <> '');
CREATE FUNCTION pgzx_as_domain(text) RETURNS pgzx_nonempty AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C;
CREATE FUNCTION pgzx_from_domain(pgzx_nonempty) RETURNS text AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C;
DO $$ BEGIN
  IF pgzx_echo_text(NULL) IS NOT NULL OR pgzx_echo_text('') IS DISTINCT FROM ''
     OR pgzx_from_domain('ok'::pgzx_nonempty) IS DISTINCT FROM 'ok' THEN RAISE EXCEPTION 'text contract'; END IF;
  BEGIN PERFORM pgzx_wrong_arg(NULL::integer); RAISE EXCEPTION 'wrong input accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_wrong_strict('call'); RAISE EXCEPTION 'strict optional input'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_as_domain(''); RAISE EXCEPTION 'unchecked domain'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_required_text(NULL); RAISE EXCEPTION 'required null'; EXCEPTION WHEN SQLSTATE '22004' THEN NULL; END;
  BEGIN PERFORM pgzx_bad_text(); RAISE EXCEPTION 'NUL'; EXCEPTION WHEN SQLSTATE '22021' THEN NULL; END;
  IF current_setting('server_encoding') = 'UTF8' THEN
    BEGIN PERFORM pgzx_bad_encoding(); RAISE EXCEPTION 'encoding'; EXCEPTION WHEN SQLSTATE '22021' THEN NULL; END;
  END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_typed_identity(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_typed_void() RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_typed_error(integer) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_sql_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
CREATE FUNCTION pgzx_typed_raise(boolean) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_typed_wrong_arity() RETURNS text AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C;
CREATE FUNCTION pgzx_typed_wrong_result(text) RETURNS integer AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C;
CREATE FUNCTION pgzx_typed_set(text) RETURNS SETOF text AS '$libdir/pgzx_unit','pgzx_echo_text' LANGUAGE C;
CREATE FUNCTION pgzx_typed_required_strict(text) RETURNS text AS '$libdir/pgzx_unit','pgzx_required_text' LANGUAGE C STRICT;
DO $$
DECLARE i integer; flag boolean; states text[] := ARRAY['42804','22004','22021','54000','53200','XX000'];
BEGIN
  IF pgzx_typed_identity(NULL) IS NOT NULL OR pgzx_typed_identity(42) IS DISTINCT FROM 42
     OR pgzx_typed_void() IS NULL OR pgzx_typed_required_strict('ok') IS DISTINCT FROM 'ok' THEN
    RAISE EXCEPTION 'typed result contract';
  END IF;
  BEGIN PERFORM pgzx_typed_wrong_arity(); RAISE EXCEPTION 'wrong arity'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_typed_wrong_result('call'); RAISE EXCEPTION 'wrong result'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_typed_set('call'); RAISE EXCEPTION 'set result'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  FOR i IN 0..5 LOOP
    BEGIN
      PERFORM pgzx_typed_error(i);
      RAISE EXCEPTION 'missing typed error';
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE IS DISTINCT FROM states[i+1] THEN RAISE; END IF;
      IF i < 4 AND SQLERRM NOT LIKE 'SQL conversion failed: %' THEN RAISE; END IF;
      IF i = 5 AND SQLERRM IS DISTINCT FROM 'Unexpected error: TypedCallbackFailure' THEN RAISE; END IF;
    END;
    IF pgzx_sql_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'skipped typed defer'; END IF;
  END LOOP;
  FOREACH flag IN ARRAY ARRAY[false,true] LOOP
    BEGIN
      PERFORM pgzx_typed_raise(flag);
      RAISE EXCEPTION 'missing typed PGErrorStack';
    EXCEPTION WHEN SQLSTATE '22012' THEN NULL;
    END;
    IF pgzx_sql_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'skipped typed SPI defer'; END IF;
  END LOOP;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_echo_bytes(bytea) RETURNS bytea AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_new_bytes() RETURNS bytea AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_storage_kind(bytea) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE TEMP TABLE pgzx_blobs(s bytea, c bytea, x bytea);
ALTER TABLE pgzx_blobs ALTER COLUMN c SET STORAGE MAIN;
ALTER TABLE pgzx_blobs ALTER COLUMN c SET COMPRESSION pglz;
ALTER TABLE pgzx_blobs ALTER COLUMN x SET STORAGE EXTERNAL;
INSERT INTO pgzx_blobs VALUES (decode('00ff7a','hex'), decode(repeat('ab',32768),'hex'), decode(repeat('cd',65536),'hex'));
DO $$ BEGIN
  IF pgzx_echo_bytes(NULL) IS NOT NULL OR pgzx_echo_bytes(''::bytea) IS DISTINCT FROM ''::bytea
     OR pgzx_new_bytes() IS DISTINCT FROM decode('00ff7a','hex') THEN RAISE EXCEPTION 'binary identity'; END IF;
  IF NOT EXISTS (SELECT FROM pgzx_blobs WHERE pgzx_storage_kind(s) = 1 AND pgzx_storage_kind(c) = 2
      AND pgzx_storage_kind(x) = 3 AND pg_column_compression(c) = 'pglz'
      AND pgzx_echo_bytes(s) = s AND pgzx_echo_bytes(c) = c AND pgzx_echo_bytes(x) = x)
    THEN RAISE EXCEPTION 'storage or bytes differ'; END IF;
END $$;
CREATE FUNCTION pgzx_borrowed_bytes() RETURNS bytea AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$ BEGIN
  PERFORM pgzx_borrowed_bytes();
  RAISE EXCEPTION 'borrowed result accepted';
EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: BorrowedResult' THEN RAISE; END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_echo_uuid(uuid) RETURNS uuid AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_bad_uuid(bytea) RETURNS uuid AS '$libdir/pgzx_unit','pgzx_echo_uuid' LANGUAGE C;
DO $$ BEGIN
  IF pgzx_echo_uuid(NULL) IS NOT NULL OR EXISTS (
    SELECT FROM (VALUES ('00000000-0000-0000-0000-000000000000'::uuid),
      ('00112233-4455-6677-8899-aabbccddeeff'::uuid)) v(id)
    WHERE pgzx_echo_uuid(id) IS DISTINCT FROM id) THEN RAISE EXCEPTION 'uuid mismatch'; END IF;
  BEGIN PERFORM pgzx_bad_uuid(NULL::bytea); RAISE EXCEPTION 'wrong UUID type'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
END $$;
ROLLBACK;

DROP FUNCTION pgzx_test_fmgr_mixed(integer, boolean, text);
DROP FUNCTION pgzx_test_fmgr_required(integer);
DROP FUNCTION pgzx_test_fmgr_optional_legacy(integer);
DROP FUNCTION pgzx_test_fmgr_char_round_trip("char");
DROP FUNCTION pgzx_test_fmgr_name_round_trip(name);
DROP FUNCTION pgzx_test_fmgr_missing(integer);

BEGIN;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL DateStyle TO 'ISO, YMD';
CREATE FUNCTION pgzx_values_echo_jsonb(jsonb) RETURNS jsonb AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_echo_numeric(numeric) RETURNS numeric AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_echo_date(date) RETURNS date AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_echo_time(time) RETURNS time AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_echo_timestamp(timestamp) RETURNS timestamp AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_echo_timestamptz(timestamptz) RETURNS timestamptz AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_parse_jsonb(text) RETURNS jsonb AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_parse_numeric(text) RETURNS numeric AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_parse_date(text) RETURNS date AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_parse_time(text) RETURNS time AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_parse_timestamp(text) RETURNS timestamp AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_parse_timestamptz(text) RETURNS timestamptz AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$ BEGIN
  IF pgzx_values_echo_jsonb(NULL) IS NOT NULL OR pgzx_values_echo_numeric(NULL) IS NOT NULL
     OR pgzx_values_echo_date(NULL) IS NOT NULL OR pgzx_values_echo_time(NULL) IS NOT NULL
     OR pgzx_values_echo_timestamp(NULL) IS NOT NULL OR pgzx_values_echo_timestamptz(NULL) IS NOT NULL
     OR pgzx_values_echo_jsonb('null'::jsonb) IS NULL
     OR pgzx_values_echo_jsonb('null'::jsonb) IS DISTINCT FROM 'null'::jsonb
     OR pgzx_values_parse_jsonb('{"z":1,"a":2,"z":3}') IS DISTINCT FROM '{"a":2,"z":3}'::jsonb
     OR pgzx_values_parse_numeric('9007199254740993.0100') IS DISTINCT FROM 9007199254740993.0100::numeric
     OR pgzx_values_parse_numeric('9007199254740993.0100')::text IS DISTINCT FROM '9007199254740993.0100'
     OR pgzx_values_echo_numeric('NaN'::numeric) IS DISTINCT FROM 'NaN'::numeric
     OR pgzx_values_parse_numeric('Infinity') IS DISTINCT FROM 'Infinity'::numeric
     OR pgzx_values_parse_numeric('-Infinity') IS DISTINCT FROM '-Infinity'::numeric
     OR pgzx_values_echo_date('1999-12-31') IS DISTINCT FROM DATE '1999-12-31'
     OR pgzx_values_parse_date('2000-01-01') IS DISTINCT FROM DATE '2000-01-01'
     OR pgzx_values_parse_date('0001-01-01 BC') IS DISTINCT FROM DATE '0001-01-01 BC'
     OR pgzx_values_echo_time('23:59:59.999999') IS DISTINCT FROM TIME '23:59:59.999999'
     OR pgzx_values_parse_time('24:00:00') IS DISTINCT FROM TIME '24:00:00'
     OR pgzx_values_echo_timestamp('1999-12-31 23:59:59.999999') IS DISTINCT FROM TIMESTAMP '1999-12-31 23:59:59.999999'
     OR pgzx_values_parse_timestamp('2000-01-01 02:00:00+02') IS DISTINCT FROM TIMESTAMP '2000-01-01 02:00:00'
     OR pgzx_values_echo_timestamptz('2000-01-01 02:00:00+02') IS DISTINCT FROM TIMESTAMPTZ '2000-01-01 00:00:00+00'
     OR pgzx_values_parse_timestamptz('2000-01-01 02:00:00+02') IS DISTINCT FROM TIMESTAMPTZ '2000-01-01 00:00:00+00'
     OR pgzx_values_parse_date('4714-11-24 BC') IS DISTINCT FROM DATE '4714-11-24 BC'
     OR pgzx_values_parse_date('5874897-12-31') IS DISTINCT FROM DATE '5874897-12-31'
     OR pgzx_values_parse_timestamp('294276-12-31 23:59:59.999999') IS DISTINCT FROM TIMESTAMP '294276-12-31 23:59:59.999999'
     OR pgzx_values_parse_timestamptz('294276-12-31 23:59:59.999999+00') IS DISTINCT FROM TIMESTAMPTZ '294276-12-31 23:59:59.999999+00'
     OR pgzx_values_parse_date('infinity') IS DISTINCT FROM DATE 'infinity'
     OR pgzx_values_echo_date('-infinity') IS DISTINCT FROM DATE '-infinity'
     OR pgzx_values_parse_timestamp('-infinity') IS DISTINCT FROM TIMESTAMP '-infinity'
     OR pgzx_values_echo_timestamp('infinity') IS DISTINCT FROM TIMESTAMP 'infinity'
     OR pgzx_values_parse_timestamptz('infinity') IS DISTINCT FROM TIMESTAMPTZ 'infinity'
     OR pgzx_values_echo_timestamptz('-infinity') IS DISTINCT FROM TIMESTAMPTZ '-infinity'
  THEN RAISE EXCEPTION 'native values differ from independent SQL literals'; END IF;
END $$;
CREATE FUNCTION pgzx_values_wrong_jsonb(text) RETURNS jsonb AS '$libdir/pgzx_unit','pgzx_values_echo_jsonb' LANGUAGE C;
CREATE FUNCTION pgzx_values_wrong_numeric(text) RETURNS numeric AS '$libdir/pgzx_unit','pgzx_values_echo_numeric' LANGUAGE C;
CREATE FUNCTION pgzx_values_wrong_date(text) RETURNS date AS '$libdir/pgzx_unit','pgzx_values_echo_date' LANGUAGE C;
CREATE FUNCTION pgzx_values_wrong_time(text) RETURNS time AS '$libdir/pgzx_unit','pgzx_values_echo_time' LANGUAGE C;
CREATE FUNCTION pgzx_values_wrong_timestamp(text) RETURNS timestamp AS '$libdir/pgzx_unit','pgzx_values_echo_timestamp' LANGUAGE C;
CREATE FUNCTION pgzx_values_wrong_timestamptz(text) RETURNS timestamptz AS '$libdir/pgzx_unit','pgzx_values_echo_timestamptz' LANGUAGE C;
CREATE FUNCTION pgzx_values_invalid_date(boolean) RETURNS date AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_invalid_time(boolean) RETURNS time AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_invalid_timestamp(boolean) RETURNS timestamp AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_invalid_timestamptz(boolean) RETURNS timestamptz AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_borrowed_jsonb() RETURNS jsonb AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_values_borrowed_numeric() RETURNS numeric AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$
DECLARE suffix text; bad text; state text; upper boolean;
BEGIN
  FOREACH suffix IN ARRAY ARRAY['jsonb','numeric','date','time','timestamp','timestamptz'] LOOP
    BEGIN
      EXECUTE format('SELECT pgzx_values_wrong_%s(NULL::text)', suffix);
      RAISE EXCEPTION 'mismatch accepted even with NULL';
    EXCEPTION WHEN SQLSTATE '42804' THEN NULL;
    END;
    bad := CASE suffix WHEN 'jsonb' THEN '{' WHEN 'numeric' THEN 'not numeric'
             WHEN 'date' THEN '2000-02-30' WHEN 'time' THEN '24:00:00.000001' ELSE '2000-02-30 00:00:00' END;
    state := CASE WHEN suffix IN ('jsonb','numeric') THEN '22P02' ELSE '22008' END;
    BEGIN
      EXECUTE format('SELECT pgzx_values_parse_%s($1)', suffix) USING bad;
      RAISE EXCEPTION 'malformed native input accepted';
    EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM state THEN RAISE; END IF;
    END;
    IF pgzx_values_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'native input skipped Zig defer'; END IF;
  END LOOP;
  FOREACH suffix IN ARRAY ARRAY['date','time','timestamp','timestamptz'] LOOP
    FOREACH upper IN ARRAY ARRAY[false,true] LOOP
      BEGIN
        EXECUTE format('SELECT pgzx_values_invalid_%s($1)', suffix) USING upper;
        RAISE EXCEPTION 'invalid binary date/time accepted';
      EXCEPTION WHEN SQLSTATE '22008' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  FOREACH suffix IN ARRAY ARRAY['jsonb','numeric'] LOOP
    BEGIN
      EXECUTE format('SELECT pgzx_values_borrowed_%s()', suffix);
      RAISE EXCEPTION 'expired native borrow returned';
    EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
    END;
  END LOOP;
END $$;
CREATE DOMAIN pgzx_values_positive AS numeric CHECK (VALUE > 0);
CREATE FUNCTION pgzx_values_from_domain(pgzx_values_positive) RETURNS numeric AS '$libdir/pgzx_unit','pgzx_values_echo_numeric' LANGUAGE C;
CREATE FUNCTION pgzx_values_as_domain(numeric) RETURNS pgzx_values_positive AS '$libdir/pgzx_unit','pgzx_values_echo_numeric' LANGUAGE C;
DO $$ BEGIN
  IF pgzx_values_from_domain(1.0100) IS DISTINCT FROM 1.0100::numeric
     OR pgzx_values_from_domain(NULL) IS NOT NULL THEN RAISE EXCEPTION 'native domain read'; END IF;
  BEGIN PERFORM pgzx_values_as_domain(-1); RAISE EXCEPTION 'domain constraints bypassed'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_values_as_domain(NULL); RAISE EXCEPTION 'domain NULL bypassed'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
END $$;
CREATE FUNCTION pgzx_values_jsonb_storage(jsonb) RETURNS integer AS '$libdir/pgzx_unit','pgzx_storage_kind' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_values_numeric_storage(numeric) RETURNS integer AS '$libdir/pgzx_unit','pgzx_storage_kind' LANGUAGE C STRICT;
CREATE TEMP TABLE pgzx_values_toast(s jsonb, c jsonb, x jsonb, ns numeric, nc numeric, nx numeric);
ALTER TABLE pgzx_values_toast ALTER COLUMN c SET STORAGE MAIN;
ALTER TABLE pgzx_values_toast ALTER COLUMN c SET COMPRESSION pglz;
ALTER TABLE pgzx_values_toast ALTER COLUMN x SET STORAGE EXTERNAL;
ALTER TABLE pgzx_values_toast ALTER COLUMN nc SET STORAGE MAIN;
ALTER TABLE pgzx_values_toast ALTER COLUMN nc SET COMPRESSION pglz;
ALTER TABLE pgzx_values_toast ALTER COLUMN nx SET STORAGE EXTERNAL;
INSERT INTO pgzx_values_toast SELECT 'null'::jsonb,j,j,1.0100,n,n FROM
  (SELECT jsonb_build_object('k',repeat('z',20000)) j, repeat('1234567890',2000)::numeric n) v;
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pgzx_values_toast WHERE pgzx_values_jsonb_storage(s) = 1
      AND pgzx_values_jsonb_storage(c) = 2 AND pgzx_values_jsonb_storage(x) = 3
      AND pgzx_values_numeric_storage(ns) = 1 AND pgzx_values_numeric_storage(nc) = 2 AND pgzx_values_numeric_storage(nx) = 3
      AND pgzx_values_echo_jsonb(s) = 'null'::jsonb
      AND pgzx_values_echo_jsonb(c) = jsonb_build_object('k',repeat('z',20000))
      AND pgzx_values_echo_jsonb(x) = jsonb_build_object('k',repeat('z',20000))
      AND pgzx_values_echo_numeric(ns)::text = '1.0100'
      AND pgzx_values_echo_numeric(nc) = repeat('1234567890',2000)::numeric
      AND pgzx_values_echo_numeric(nx) = repeat('1234567890',2000)::numeric)
    THEN RAISE EXCEPTION 'native short/compressed/external storage or value differs'; END IF;
END $$;
ROLLBACK;

BEGIN;
SET LOCAL IntervalStyle TO postgres;
CREATE FUNCTION pgzx_native_echo_interval(interval) RETURNS interval AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_native_echo_inet(inet) RETURNS inet AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_native_echo_cidr(cidr) RETURNS cidr AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_native_parse_interval(text) RETURNS interval AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_native_parse_inet(text) RETURNS inet AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_native_parse_cidr(text) RETURNS cidr AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_native_wrong_interval(text) RETURNS interval AS '$libdir/pgzx_unit','pgzx_native_echo_interval' LANGUAGE C;
CREATE FUNCTION pgzx_native_wrong_inet(text) RETURNS inet AS '$libdir/pgzx_unit','pgzx_native_echo_inet' LANGUAGE C;
CREATE FUNCTION pgzx_native_wrong_cidr(text) RETURNS cidr AS '$libdir/pgzx_unit','pgzx_native_echo_cidr' LANGUAGE C;
DO $$
BEGIN
  IF pgzx_native_echo_interval(NULL) IS NOT NULL
     OR pgzx_native_echo_inet(NULL) IS NOT NULL
     OR pgzx_native_echo_cidr(NULL) IS NOT NULL
     OR pgzx_native_echo_interval('1 year 2 mons -3 days 00:00:00.000007'::interval)
          IS DISTINCT FROM '1 year 2 mons -3 days 00:00:00.000007'::interval
     OR pgzx_native_parse_interval('1 year 2 mons -3 days 00:00:00.000007')
          IS DISTINCT FROM '1 year 2 mons -3 days 00:00:00.000007'::interval
     OR pgzx_native_echo_inet('192.0.2.129/25'::inet) IS DISTINCT FROM '192.0.2.129/25'::inet
     OR pgzx_native_parse_inet('192.0.2.129/25') IS DISTINCT FROM '192.0.2.129/25'::inet
     OR pgzx_native_echo_cidr('2001:db8::/64'::cidr) IS DISTINCT FROM '2001:db8::/64'::cidr
     OR pgzx_native_parse_cidr('2001:db8::/64') IS DISTINCT FROM '2001:db8::/64'::cidr THEN
    RAISE EXCEPTION 'native interval or network function differs';
  END IF;
  BEGIN PERFORM pgzx_native_wrong_interval(NULL::text); RAISE EXCEPTION 'wrong interval input accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_native_wrong_inet(NULL::text); RAISE EXCEPTION 'wrong inet input accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_native_wrong_cidr(NULL::text); RAISE EXCEPTION 'wrong cidr input accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_native_parse_inet('not-an-address'); RAISE EXCEPTION 'bad inet accepted'; EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END;
  BEGIN PERFORM pgzx_native_parse_cidr('not-an-address'); RAISE EXCEPTION 'bad cidr accepted'; EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END;
END
$$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_arrays_echo_int4(integer[]) RETURNS integer[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_int4' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_text(text[]) RETURNS text[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_text' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_bytea(bytea[]) RETURNS bytea[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_bytea' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_uuid(uuid[]) RETURNS uuid[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_uuid' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_jsonb(jsonb[]) RETURNS jsonb[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_jsonb' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_numeric(numeric[]) RETURNS numeric[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_numeric' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_date(date[]) RETURNS date[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_date' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_time(time[]) RETURNS time[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_time' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_timestamp(timestamp[]) RETURNS timestamp[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_timestamp' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_echo_timestamptz(timestamptz[]) RETURNS timestamptz[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_timestamptz' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_borrowed() RETURNS jsonb[] AS '$libdir/pgzx_unit','pgzx_arrays_borrowed' LANGUAGE C;
DO $$ BEGIN
  IF pgzx_arrays_echo_int4('[0:1][-2:-1]={{1,NULL},{3,4}}'::int4[]) IS DISTINCT FROM '[0:1][-2:-1]={{1,NULL},{3,4}}'::int4[]
     OR pgzx_arrays_echo_text('{}'::text[]) IS DISTINCT FROM '{}'::text[]
     OR pgzx_arrays_echo_int4(NULL) IS NOT NULL
     OR pgzx_arrays_echo_int4(ARRAY[NULL,NULL]::int4[]) IS DISTINCT FROM ARRAY[NULL,NULL]::int4[]
     OR pgzx_arrays_echo_bytea(ARRAY[decode('00ff00','hex'),NULL,decode('01','hex')]) IS DISTINCT FROM ARRAY[decode('00ff00','hex'),NULL,decode('01','hex')]
     OR pgzx_arrays_echo_uuid(ARRAY['00010203-0405-0607-0809-0a0b0c0d0e0f',NULL]::uuid[]) IS DISTINCT FROM ARRAY['00010203-0405-0607-0809-0a0b0c0d0e0f',NULL]::uuid[]
     OR pgzx_arrays_echo_jsonb(ARRAY['null',NULL,'{"a":1}']::jsonb[]) IS DISTINCT FROM ARRAY['null',NULL,'{"a":1}']::jsonb[]
     OR pgzx_arrays_echo_numeric(ARRAY[9007199254740993.0100,NULL,'NaN'::numeric]) IS DISTINCT FROM ARRAY[9007199254740993.0100,NULL,'NaN'::numeric]
     OR (pgzx_arrays_echo_numeric(ARRAY[9007199254740993.0100]))[1]::text IS DISTINCT FROM '9007199254740993.0100'
     OR pgzx_arrays_echo_date(ARRAY['1999-12-31',NULL,'infinity']::date[]) IS DISTINCT FROM ARRAY['1999-12-31',NULL,'infinity']::date[]
     OR pgzx_arrays_echo_time(ARRAY['23:59:59.999999',NULL,'24:00:00']::time[]) IS DISTINCT FROM ARRAY['23:59:59.999999',NULL,'24:00:00']::time[]
     OR pgzx_arrays_echo_timestamp(ARRAY['1999-12-31 23:59:59.999999',NULL,'infinity']::timestamp[]) IS DISTINCT FROM ARRAY['1999-12-31 23:59:59.999999',NULL,'infinity']::timestamp[]
     OR pgzx_arrays_echo_timestamptz(ARRAY['2000-01-01 02:00:00+02',NULL,'-infinity']::timestamptz[]) IS DISTINCT FROM ARRAY['2000-01-01 00:00:00+00',NULL,'-infinity']::timestamptz[]
    THEN RAISE EXCEPTION 'array identity differs'; END IF;
  BEGIN PERFORM pgzx_arrays_borrowed(); RAISE EXCEPTION 'expired array borrow returned'; EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
END $$;
CREATE FUNCTION pgzx_arrays_wrong_input(text[]) RETURNS integer[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_int4' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_wrong_result(integer[]) RETURNS text[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_int4' LANGUAGE C;
CREATE DOMAIN pgzx_arrays_positive AS integer[] CHECK (0 < ALL(VALUE));
CREATE FUNCTION pgzx_arrays_from_domain(pgzx_arrays_positive) RETURNS integer[] AS '$libdir/pgzx_unit','pgzx_arrays_echo_int4' LANGUAGE C;
CREATE FUNCTION pgzx_arrays_as_domain(integer[]) RETURNS pgzx_arrays_positive AS '$libdir/pgzx_unit','pgzx_arrays_echo_int4' LANGUAGE C;
DO $$ BEGIN
  BEGIN PERFORM pgzx_arrays_wrong_input(ARRAY['x']); RAISE EXCEPTION 'wrong array input accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_arrays_wrong_input(NULL); RAISE EXCEPTION 'wrong NULL array input accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_arrays_wrong_result(ARRAY[1]); RAISE EXCEPTION 'wrong array output accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_arrays_wrong_result(NULL); RAISE EXCEPTION 'wrong NULL array output accepted'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  IF pgzx_arrays_from_domain(ARRAY[1,2]) IS DISTINCT FROM ARRAY[1,2] OR pgzx_arrays_from_domain(NULL) IS NOT NULL THEN RAISE EXCEPTION 'array domain read'; END IF;
  BEGIN PERFORM pgzx_arrays_as_domain(ARRAY[-1]); RAISE EXCEPTION 'array domain constraints bypassed'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  BEGIN PERFORM pgzx_arrays_as_domain(NULL); RAISE EXCEPTION 'array domain NULL bypassed'; EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
END $$;
CREATE FUNCTION pgzx_arrays_storage(text[]) RETURNS integer AS '$libdir/pgzx_unit','pgzx_storage_kind' LANGUAGE C STRICT;
CREATE TEMP TABLE pgzx_arrays_toast(s text[], c text[], x text[]);
ALTER TABLE pgzx_arrays_toast ALTER COLUMN c SET STORAGE MAIN;
ALTER TABLE pgzx_arrays_toast ALTER COLUMN c SET COMPRESSION pglz;
ALTER TABLE pgzx_arrays_toast ALTER COLUMN x SET STORAGE EXTERNAL;
INSERT INTO pgzx_arrays_toast(s) VALUES (ARRAY['a',NULL]);
INSERT INTO pgzx_arrays_toast(c,x) SELECT a,a FROM (SELECT ARRAY[repeat('z',20000),NULL,'last'] a) v;
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pgzx_arrays_toast WHERE pgzx_arrays_storage(s) = 1 AND pgzx_arrays_echo_text(s) = ARRAY['a',NULL])
     OR NOT EXISTS (SELECT FROM pgzx_arrays_toast WHERE pgzx_arrays_storage(c) = 2 AND pgzx_arrays_storage(x) = 3
      AND pgzx_arrays_echo_text(c) = ARRAY[repeat('z',20000),NULL,'last']
      AND pgzx_arrays_echo_text(x) = ARRAY[repeat('z',20000),NULL,'last'])
    THEN RAISE EXCEPTION 'array short/compressed/external storage or value differs'; END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_plans_raise(integer) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_plans_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_plans_nested(integer) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_plans_outer() RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TEMP TABLE pgzx_plan_errors(n integer);
CREATE FUNCTION pgzx_plans_recover() RETURNS integer LANGUAGE plpgsql AS $$
BEGIN
  BEGIN PERFORM pgzx_plans_raise(8);
  EXCEPTION WHEN invalid_text_representation THEN RETURN 9;
  END;
  RAISE EXCEPTION 'expected nested error';
END $$;
CREATE FUNCTION pgzx_plans_recovered() RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$
DECLARE mode integer; pass integer; expected text; portals bigint;
BEGIN
  SELECT count(*) INTO portals FROM pg_cursors;
  FOR pass IN 1..2 LOOP
    IF pgzx_plans_nested(7) IS DISTINCT FROM 'nested:7'
       OR pgzx_plans_outer() IS DISTINCT FROM 'nested:3'
       OR pgzx_plans_recovered() IS DISTINCT FROM 9 THEN
      RAISE EXCEPTION 'real nested prepared execution or cursor fetch differs';
    END IF;
    FOR mode IN 0..8 LOOP
      expected := (ARRAY['42601','22012','22012','0A000','0A000','22008','22012','42P01','22P02'])[mode+1];
      BEGIN
        PERFORM pgzx_plans_raise(mode);
        RAISE EXCEPTION 'prepared backend error was swallowed';
      EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE IS DISTINCT FROM expected THEN RAISE; END IF;
      END;
      IF pgzx_plans_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'prepared error skipped Zig cleanup'; END IF;
      IF (SELECT count(*) FROM pg_cursors) IS DISTINCT FROM portals THEN RAISE EXCEPTION 'prepared portal leaked through finish or error'; END IF;
      IF pgzx_plans_nested(mode) IS DISTINCT FROM 'nested:' || mode::text THEN RAISE EXCEPTION 'SPI frame not restored after prepared error'; END IF;
    END LOOP;
  END LOOP;
  IF EXISTS (SELECT FROM pgzx_plan_errors) THEN RAISE EXCEPTION 'read-only prepared execution wrote rows'; END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_labels(integer) RETURNS TABLE(n integer,label text) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_sets_calls() RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_sets_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_sets_void() RETURNS SETOF integer AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$ BEGIN
  IF (SELECT array_agg(v ORDER BY v) FROM pgzx_series(3) v) IS DISTINCT FROM '{0,1,2}'::int4[] THEN RAISE EXCEPTION 'series values differ'; END IF;
  IF (SELECT array_agg(v ORDER BY v) FROM (SELECT pgzx_series(3) v) t) IS DISTINCT FROM '{0,1,2}'::int4[] THEN RAISE EXCEPTION 'target-list series differs'; END IF;
  IF EXISTS (SELECT FROM pgzx_series(0)) OR EXISTS (SELECT FROM (SELECT pgzx_series(0)) t) OR EXISTS (SELECT FROM pgzx_sets_void()) THEN RAISE EXCEPTION 'empty set has rows'; END IF;
  IF (SELECT count(*) FROM pgzx_series(10000)) <> 10000 THEN RAISE EXCEPTION 'many rows truncated'; END IF;
  IF (SELECT array_agg(n ORDER BY n) FROM pgzx_labels(3)) IS DISTINCT FROM '{0,1,2}'::int4[]
     OR (SELECT array_agg(label ORDER BY n) FROM pgzx_labels(3)) IS DISTINCT FROM ARRAY['label',NULL,'label'] THEN RAISE EXCEPTION 'independent table columns differ'; END IF;
  IF (SELECT array_agg(label ORDER BY n) FROM (SELECT (pgzx_labels(3)).*) t) IS DISTINCT FROM ARRAY['label',NULL,'label'] THEN RAISE EXCEPTION 'target-list table differs'; END IF;
  IF EXISTS (SELECT FROM pgzx_labels(0)) OR EXISTS (SELECT FROM (SELECT pgzx_labels(0)) t) THEN RAISE EXCEPTION 'empty table has rows'; END IF;
END $$;
CREATE DOMAIN pgzx_set_positive AS integer CHECK (VALUE > 0);
CREATE DOMAIN pgzx_set_label AS text CHECK (VALUE <> 'label');
CREATE TYPE pgzx_set_pair AS (n integer,label text);
CREATE DOMAIN pgzx_set_pair_domain AS pgzx_set_pair CHECK ((VALUE).n > 0);
CREATE FUNCTION pgzx_set_composite(integer) RETURNS SETOF pgzx_set_pair AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE FUNCTION pgzx_set_composite_domain(integer) RETURNS SETOF pgzx_set_pair_domain AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE FUNCTION pgzx_set_null_wrong_type(numeric) RETURNS SETOF text AS '$libdir/pgzx_unit','pgzx_sets_echo_13' LANGUAGE C;
CREATE FUNCTION pgzx_set_scalar(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C;
CREATE FUNCTION pgzx_set_wrong_type(integer) RETURNS SETOF text AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C;
CREATE FUNCTION pgzx_set_wrong_input(text) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C;
CREATE FUNCTION pgzx_set_wrong_arity() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C;
CREATE FUNCTION pgzx_set_wrong_width(integer) RETURNS TABLE(n integer) AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE FUNCTION pgzx_set_wrong_field(integer) RETURNS TABLE(n integer,label bytea) AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE FUNCTION pgzx_set_extra_field(integer) RETURNS TABLE(n integer,label text,extra integer) AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE TYPE pgzx_set_dropped_row AS (n integer,label text,extra integer);
ALTER TYPE pgzx_set_dropped_row DROP ATTRIBUTE extra;
CREATE FUNCTION pgzx_set_dropped(integer) RETURNS SETOF pgzx_set_dropped_row AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE FUNCTION pgzx_set_domain(integer) RETURNS SETOF pgzx_set_positive AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C;
CREATE FUNCTION pgzx_set_field_domain(integer) RETURNS TABLE(n integer,label pgzx_set_label) AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C;
CREATE FUNCTION pgzx_set_scalar_as_set() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_sets_calls' LANGUAGE C;
CREATE FUNCTION pgzx_set_strict(numeric) RETURNS SETOF numeric AS '$libdir/pgzx_unit','pgzx_sets_echo_13' LANGUAGE C STRICT;
DO $$
DECLARE q text; before_calls integer;
BEGIN
  IF (SELECT array_agg(label ORDER BY n) FROM pgzx_set_composite(3)) IS DISTINCT FROM ARRAY['label',NULL,'label'] THEN RAISE EXCEPTION 'named composite differs'; END IF;
  before_calls := pgzx_sets_calls();
  FOREACH q IN ARRAY ARRAY[
    'SELECT * FROM pgzx_set_composite_domain(0)', 'SELECT pgzx_set_composite_domain(0)',
    'SELECT * FROM pgzx_set_null_wrong_type(NULL)', 'SELECT pgzx_set_null_wrong_type(NULL)',
    'SELECT * FROM pgzx_set_scalar(0)', 'SELECT pgzx_set_scalar(0)',
    'SELECT * FROM pgzx_set_wrong_type(0)', 'SELECT pgzx_set_wrong_type(0)',
    'SELECT * FROM pgzx_set_wrong_input(NULL)', 'SELECT pgzx_set_wrong_input(NULL)',
    'SELECT * FROM pgzx_set_wrong_arity()', 'SELECT pgzx_set_wrong_arity()',
    'SELECT * FROM pgzx_set_wrong_width(0)', 'SELECT pgzx_set_wrong_width(0)',
    'SELECT * FROM pgzx_set_wrong_field(0)', 'SELECT pgzx_set_wrong_field(0)',
    'SELECT * FROM pgzx_set_extra_field(0)', 'SELECT pgzx_set_extra_field(0)',
    'SELECT * FROM pgzx_set_dropped(0)', 'SELECT pgzx_set_dropped(0)',
    'SELECT * FROM pgzx_set_domain(0)', 'SELECT pgzx_set_domain(0)',
    'SELECT * FROM pgzx_set_field_domain(0)', 'SELECT pgzx_set_field_domain(0)',
    'SELECT * FROM pgzx_set_scalar_as_set()', 'SELECT pgzx_set_scalar_as_set()',
    'SELECT * FROM pgzx_set_strict(1)', 'SELECT pgzx_set_strict(1)'
  ] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'invalid SRF declaration accepted: %',q;
    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
    IF pgzx_sets_calls() <> before_calls THEN RAISE EXCEPTION 'invalid declaration invoked callback: %',q; END IF;
  END LOOP;
  BEGIN PERFORM * FROM pgzx_series(NULL); RAISE EXCEPTION 'required NULL accepted';
  EXCEPTION WHEN null_value_not_allowed THEN NULL; END;
END $$;
CREATE FUNCTION pgzx_set_from_domain(pgzx_set_positive) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C;
CREATE FUNCTION pgzx_sets_failing(integer) RETURNS SETOF text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_sets_borrowed() RETURNS SETOF jsonb AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$
DECLARE mode integer; q text; expected text;
BEGIN
  IF (SELECT array_agg(v ORDER BY v) FROM pgzx_set_from_domain(3) v) IS DISTINCT FROM '{0,1,2}'::int4[] THEN RAISE EXCEPTION 'input domain rejected'; END IF;
  FOR mode IN 0..3 LOOP
    expected := (ARRAY['XX000','22P02','22021','22012'])[mode+1];
    FOREACH q IN ARRAY ARRAY[format('SELECT * FROM pgzx_sets_failing(%s)',mode),format('SELECT pgzx_sets_failing(%s)',mode)] LOOP
      BEGIN EXECUTE q; RAISE EXCEPTION 'callback error swallowed';
      EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM expected THEN RAISE; END IF; END;
      IF pgzx_sets_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'SRF skipped Zig cleanup'; END IF;
      IF (SELECT count(*) FROM pgzx_series(2)) <> 2 THEN RAISE EXCEPTION 'SRF failed after error'; END IF;
    END LOOP;
  END LOOP;
  BEGIN PERFORM * FROM pgzx_sets_borrowed(); RAISE EXCEPTION 'expired native value accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  IF pgzx_sets_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'borrowed output skipped cleanup'; END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_sets_calls() RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TYPE pgzx_set_limited_native AS (j jsonb,n numeric(3,0),a text[],b bytea,d date);
CREATE FUNCTION pgzx_set_limited_native(jsonb,numeric,text[],bytea) RETURNS SETOF pgzx_set_limited_native AS '$libdir/pgzx_unit','pgzx_sets_native' LANGUAGE C;
CREATE FUNCTION pgzx_set_limited_empty(numeric) RETURNS SETOF pgzx_set_limited_native AS '$libdir/pgzx_unit','pgzx_sets_native_empty' LANGUAGE C;
CREATE FUNCTION pgzx_set_native_record(jsonb,numeric,text[],bytea) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_sets_native' LANGUAGE C;
CREATE FUNCTION pgzx_set_empty_record(numeric) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_sets_native_empty' LANGUAGE C;
DO $$
DECLARE q text; before_calls integer;
BEGIN
  before_calls := pgzx_sets_calls();
  FOREACH q IN ARRAY ARRAY[
    'SELECT * FROM pgzx_set_limited_native(''{}'',1000,ARRAY[''x''],decode(''00'',''hex''))',
    'SELECT pgzx_set_limited_native(''{}'',1000,ARRAY[''x''],decode(''00'',''hex''))',
    'SELECT * FROM pgzx_set_limited_empty(1000)', 'SELECT pgzx_set_limited_empty(1000)',
    'SELECT * FROM pgzx_set_limited_empty(NULL)', 'SELECT pgzx_set_limited_empty(NULL)',
    'SELECT * FROM pgzx_set_native_record(''{}'',1000,ARRAY[''x''],decode(''00'',''hex'')) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)',
    'SELECT * FROM pgzx_set_native_record(''{}'',1,ARRAY[''x''],decode(''00'',''hex'')) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)',
    'SELECT * FROM pgzx_set_empty_record(1000) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)',
    'SELECT * FROM pgzx_set_empty_record(NULL) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)'
  ] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'constrained SRF declaration accepted: %',q;
    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
    IF pgzx_sets_calls() <> before_calls THEN RAISE EXCEPTION 'constrained declaration invoked callback: %',q; END IF;
  END LOOP;
  IF (SELECT count(*) FROM pgzx_set_native_record('{}',1000,ARRAY['x'],decode('00','hex')) AS r(j jsonb,n numeric,a text[],b bytea,d date)) <> 2
     OR EXISTS (SELECT FROM pgzx_set_empty_record(NULL) AS r(j jsonb,n numeric,a text[],b bytea,d date)) THEN
    RAISE EXCEPTION 'unconstrained record failed';
  END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_sum(integer) (SFUNC=pgzx_step, STYPE=bigint, FINALFUNC=pgzx_final);
DO $$ BEGIN
  IF (SELECT pgzx_sum(x) FROM (VALUES (1),(NULL),(4)) v(x)) IS DISTINCT FROM 5::bigint
     OR EXISTS (SELECT FROM (SELECT g,pgzx_sum(x) got,sum(x) expected FROM
       (VALUES (1,1),(1,NULL),(1,4),(2,NULL),(2,NULL),(3,-7),(3,2)) v(g,x) GROUP BY g) t WHERE got IS DISTINCT FROM expected)
     OR (SELECT pgzx_sum(x) FROM (SELECT 1 x WHERE false) v) IS NOT NULL THEN
    RAISE EXCEPTION 'aggregate groups, NULL policy or empty input differs';
  END IF;
END $$;
CREATE FUNCTION pgzx_ag_text_step(text,text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_ag_text_final(text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_ag_length_final(text) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_cat(text) (SFUNC=pgzx_ag_text_step,STYPE=text,FINALFUNC=pgzx_ag_text_final);
CREATE AGGREGATE pgzx_ag_cat_length(text) (SFUNC=pgzx_ag_text_step,STYPE=text,FINALFUNC=pgzx_ag_length_final);
DO $$ BEGIN
  IF EXISTS (SELECT FROM (SELECT g,pgzx_ag_cat(t ORDER BY n) got,string_agg(t,'' ORDER BY n) expected,
      pgzx_ag_cat_length(t ORDER BY n) size FROM (SELECT i%3 g,i n,CASE WHEN i%7=0 THEN NULL ELSE repeat(i::text,1000) END t
      FROM generate_series(1,90) i) v GROUP BY g) t WHERE got IS DISTINCT FROM expected OR size IS DISTINCT FROM octet_length(expected)::bigint)
     OR (SELECT pgzx_ag_cat(t) FROM (VALUES (NULL::text),(NULL)) v(t)) IS NOT NULL THEN
    RAISE EXCEPTION 'text state or final transformation differs';
  END IF;
END $$;
CREATE FUNCTION pgzx_ag_strict_step(bigint,bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_ag_strict_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE AGGREGATE pgzx_ag_strict(bigint) (SFUNC=pgzx_ag_strict_step,STYPE=bigint,FINALFUNC=pgzx_ag_strict_final);
CREATE AGGREGATE pgzx_ag_initialized(bigint) (SFUNC=pgzx_ag_strict_step,STYPE=bigint,FINALFUNC=pgzx_ag_strict_final,INITCOND='10');
DO $$ BEGIN
  IF (SELECT pgzx_ag_strict(x) FROM (VALUES (1::bigint),(NULL),(4)) v(x)) IS DISTINCT FROM 105::bigint
     OR (SELECT pgzx_ag_initialized(x) FROM (VALUES (1::bigint),(NULL),(4)) v(x)) IS DISTINCT FROM 115::bigint
     OR (SELECT pgzx_ag_strict(x) FROM (SELECT NULL::bigint x WHERE false) v) IS NOT NULL
     OR (SELECT pgzx_ag_initialized(x) FROM (SELECT NULL::bigint x WHERE false) v) IS DISTINCT FROM 110::bigint THEN
    RAISE EXCEPTION 'STRICT initialization or empty final differs';
  END IF;
END $$;
CREATE FUNCTION pgzx_ag_bad_input(bigint,text) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_step' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_bad_input(text) (SFUNC=pgzx_ag_bad_input,STYPE=bigint,FINALFUNC=pgzx_final);
CREATE FUNCTION pgzx_ag_bad_arity(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_step' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_bad_arity(*) (SFUNC=pgzx_ag_bad_arity,STYPE=bigint,FINALFUNC=pgzx_final);
CREATE FUNCTION pgzx_ag_bad_final(bigint) RETURNS text AS '$libdir/pgzx_unit','pgzx_final' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_bad_final(integer) (SFUNC=pgzx_step,STYPE=bigint,FINALFUNC=pgzx_ag_bad_final);
CREATE FUNCTION pgzx_ag_optional_strict(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_step' LANGUAGE C STRICT;
CREATE AGGREGATE pgzx_ag_optional_strict(integer) (SFUNC=pgzx_ag_optional_strict,STYPE=bigint,FINALFUNC=pgzx_final,INITCOND='0');
CREATE FUNCTION pgzx_ag_required(bigint,bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_ag_strict_step' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_required(bigint) (SFUNC=pgzx_ag_required,STYPE=bigint,FINALFUNC=pgzx_ag_strict_final,INITCOND='0');
CREATE DOMAIN pgzx_ag_positive AS bigint CHECK (VALUE > 0);
CREATE FUNCTION pgzx_ag_domain_final(bigint) RETURNS pgzx_ag_positive AS '$libdir/pgzx_unit','pgzx_final' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_domain(integer) (SFUNC=pgzx_step,STYPE=bigint,FINALFUNC=pgzx_ag_domain_final);
DO $$
DECLARE q text;
BEGIN
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_step(NULL,NULL)','SELECT pgzx_step(0,1)','SELECT pgzx_final(NULL)',
    'SELECT pgzx_final(1)','SELECT pgzx_ag_strict_step(0,1)','SELECT pgzx_ag_strict_final(1)'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'direct aggregate support call accepted: %',q;
    EXCEPTION WHEN feature_not_supported THEN
      IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlAggregateContext' THEN RAISE; END IF;
    END;
  END LOOP;
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_ag_bad_input(NULL::text)','SELECT pgzx_ag_bad_input(''x''::text)',
    'SELECT pgzx_ag_bad_arity(*)','SELECT pgzx_ag_bad_final(NULL::integer)',
    'SELECT pgzx_ag_bad_final(x) FROM (SELECT 1 x WHERE false) v',
    'SELECT pgzx_ag_optional_strict(1)','SELECT pgzx_ag_domain(-1)',
    'SELECT pgzx_ag_domain(x) FROM (SELECT 1 x WHERE false) v'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'invalid aggregate SQL declaration accepted: %',q;
    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  END LOOP;
  BEGIN PERFORM pgzx_ag_required(NULL::bigint); RAISE EXCEPTION 'required aggregate input NULL accepted';
  EXCEPTION WHEN null_value_not_allowed THEN NULL; END;
END $$;
CREATE FUNCTION pgzx_ag_failing_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_ag_failing_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_ag_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_error_step(integer) (SFUNC=pgzx_ag_failing_step,STYPE=bigint,FINALFUNC=pgzx_final);
CREATE AGGREGATE pgzx_ag_error_final(integer) (SFUNC=pgzx_step,STYPE=bigint,FINALFUNC=pgzx_ag_failing_final);
CREATE FUNCTION pgzx_ag_borrowed_step(bytea,bytea) RETURNS bytea AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_ag_borrowed_final(bytea) RETURNS bytea AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_ag_borrowed(bytea) (SFUNC=pgzx_ag_borrowed_step,STYPE=bytea,FINALFUNC=pgzx_ag_borrowed_final);
DO $$
DECLARE mode integer; phase text; expected text; message text;
BEGIN
  FOR mode IN 0..3 LOOP
    expected := (ARRAY['XX000','22P02','22012','22004'])[mode+1];
    message := (ARRAY['Unexpected error: AggregateCallbackFailed','invalid input syntax for type numeric: "invalid aggregate numeric"',
      'division by zero','SQL conversion failed: UnexpectedNullValue'])[mode+1];
    FOREACH phase IN ARRAY ARRAY['step','final'] LOOP
      BEGIN EXECUTE format('SELECT pgzx_ag_error_%s(%s)',phase,mode); RAISE EXCEPTION 'aggregate callback error swallowed';
      EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM expected OR SQLERRM IS DISTINCT FROM message THEN RAISE; END IF; END;
      IF pgzx_ag_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'aggregate skipped Zig cleanup'; END IF;
      IF (SELECT pgzx_sum(x) FROM (VALUES (1),(2)) v(x)) IS DISTINCT FROM 3::bigint THEN RAISE EXCEPTION 'aggregate failed after error'; END IF;
    END LOOP;
  END LOOP;
  BEGIN PERFORM pgzx_ag_borrowed(decode('00','hex')); RAISE EXCEPTION 'expired aggregate borrowed result accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  IF pgzx_ag_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'borrowed aggregate skipped cleanup'; END IF;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_trigger_change() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_edit() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_delete() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_log() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_proceed() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TABLE pgzx_trigger_rows(v integer);
CREATE TRIGGER change BEFORE INSERT OR UPDATE ON pgzx_trigger_rows FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_change();
DO $$ DECLARE got integer[]; BEGIN
  WITH inserted AS (INSERT INTO pgzx_trigger_rows VALUES(4),(-1) RETURNING v) SELECT array_agg(v) INTO got FROM inserted;
  IF got IS DISTINCT FROM ARRAY[5] THEN RAISE EXCEPTION 'INSERT modification/skip differs'; END IF;
  WITH updated AS (UPDATE pgzx_trigger_rows SET v=-1 RETURNING v) SELECT array_agg(v) INTO got FROM updated;
  IF got IS NOT NULL OR (SELECT v FROM pgzx_trigger_rows) <> 5 THEN RAISE EXCEPTION 'UPDATE skip differs'; END IF;
  UPDATE pgzx_trigger_rows SET v=20;
  IF (SELECT v FROM pgzx_trigger_rows) <> 21 THEN RAISE EXCEPTION 'UPDATE replacement differs'; END IF;
END $$;
CREATE TABLE pgzx_trigger_nullable(v integer);
CREATE TRIGGER unchanged BEFORE INSERT ON pgzx_trigger_nullable FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_proceed();
INSERT INTO pgzx_trigger_nullable VALUES(NULL);
DO $$ BEGIN
  IF (SELECT count(*) FROM pgzx_trigger_nullable WHERE v IS NULL) <> 1 THEN RAISE EXCEPTION 'SQL NULL confused with skip'; END IF;
END $$;
CREATE TABLE pgzx_trigger_edits(v integer,t text,b bytea);
ALTER TABLE pgzx_trigger_edits ALTER COLUMN t SET STORAGE EXTERNAL;
ALTER TABLE pgzx_trigger_edits ALTER COLUMN b SET STORAGE EXTERNAL;
INSERT INTO pgzx_trigger_edits VALUES(5,repeat('old',20000),decode(repeat('00ff',15000),'hex'));
CREATE TRIGGER edit BEFORE INSERT OR UPDATE ON pgzx_trigger_edits FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_edit();
UPDATE pgzx_trigger_edits SET v=105,t=repeat('new',20000);
INSERT INTO pgzx_trigger_edits VALUES(0,'null me',decode('00ff','hex')),(1,NULL,decode('ff00','hex'));
DO $$ BEGIN
  IF (SELECT count(*) FROM pgzx_trigger_edits) <> 3
     OR NOT EXISTS (SELECT FROM pgzx_trigger_edits WHERE v=116 AND t=repeat('new',20000) AND b=decode(repeat('00ff',15000),'hex'))
     OR NOT EXISTS (SELECT FROM pgzx_trigger_edits WHERE v=11 AND t IS NULL AND b=decode('00ff','hex'))
     OR NOT EXISTS (SELECT FROM pgzx_trigger_edits WHERE v=12 AND t='filled' AND b=decode('ff00','hex')) THEN
    RAISE EXCEPTION 'sequential edits, OLD/NEW lifetime or NULL replacement differs';
  END IF;
END $$;
CREATE TABLE pgzx_trigger_log(event text,timing text,level text,old_n integer,new_n integer);
CREATE TABLE pgzx_trigger_logged(v integer);
CREATE TRIGGER log AFTER INSERT OR UPDATE OR DELETE ON pgzx_trigger_logged FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_log();
CREATE TRIGGER del BEFORE DELETE ON pgzx_trigger_logged FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_delete();
CREATE TRIGGER stmt_before BEFORE UPDATE OR TRUNCATE ON pgzx_trigger_logged FOR EACH STATEMENT EXECUTE FUNCTION pgzx_trigger_log();
CREATE TRIGGER stmt_after AFTER UPDATE OR TRUNCATE ON pgzx_trigger_logged FOR EACH STATEMENT EXECUTE FUNCTION pgzx_trigger_log();
INSERT INTO pgzx_trigger_logged VALUES(1),(-1);
UPDATE pgzx_trigger_logged SET v=2 WHERE v=1;
UPDATE pgzx_trigger_logged SET v=99 WHERE false;
DELETE FROM pgzx_trigger_logged;
DO $$ BEGIN
  IF (SELECT array_agg(v) FROM pgzx_trigger_logged) IS DISTINCT FROM ARRAY[-1]
     OR (SELECT count(*) FROM pgzx_trigger_log) <> 8
     OR (SELECT count(*) FROM pgzx_trigger_log WHERE event='insert' AND timing='after' AND level='row') <> 2
     OR (SELECT count(*) FROM pgzx_trigger_log WHERE event='update' AND old_n=1 AND new_n=2) <> 1
     OR (SELECT count(*) FROM pgzx_trigger_log WHERE event='delete' AND old_n=2) <> 1
     OR (SELECT count(*) FROM pgzx_trigger_log WHERE event='update' AND timing='before' AND level='statement') <> 2
     OR (SELECT count(*) FROM pgzx_trigger_log WHERE event='update' AND timing='after' AND level='statement') <> 2 THEN
    RAISE EXCEPTION 'DELETE OLD, AFTER logging or zero-row statements differ';
  END IF;
END $$;
TRUNCATE pgzx_trigger_logged;
DO $$ BEGIN
  IF (SELECT count(*) FROM pgzx_trigger_log WHERE event='truncate' AND level='statement') <> 2 THEN RAISE EXCEPTION 'TRUNCATE statement event differs'; END IF;
END $$;
CREATE FUNCTION pgzx_trigger_old() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_new() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_write() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TABLE pgzx_trigger_context(v integer);
INSERT INTO pgzx_trigger_context VALUES(1);
DO $$
DECLARE firing text; level text; callback text; command text;
BEGIN
  FOR firing,level,callback,command IN SELECT * FROM (VALUES
    ('BEFORE INSERT','ROW','old','INSERT INTO pgzx_trigger_context VALUES(2)'),
    ('BEFORE DELETE','ROW','new','DELETE FROM pgzx_trigger_context'),
    ('BEFORE DELETE','ROW','write','DELETE FROM pgzx_trigger_context'),
    ('AFTER UPDATE','ROW','write','UPDATE pgzx_trigger_context SET v=2'),
    ('BEFORE UPDATE','STATEMENT','new','UPDATE pgzx_trigger_context SET v=2 WHERE false'),
    ('AFTER DELETE','STATEMENT','old','DELETE FROM pgzx_trigger_context WHERE false'),
    ('BEFORE UPDATE','STATEMENT','write','UPDATE pgzx_trigger_context SET v=2 WHERE false')
  ) AS cases(f,l,c,q) LOOP
    EXECUTE format('CREATE TRIGGER invalid %s ON pgzx_trigger_context FOR EACH %s EXECUTE FUNCTION pgzx_trigger_%s()',firing,level,callback);
    BEGIN EXECUTE command; RAISE EXCEPTION 'invalid trigger operation accepted: % % %',firing,level,callback;
    EXCEPTION WHEN trigger_protocol_violated THEN NULL; END;
    DROP TRIGGER invalid ON pgzx_trigger_context;
  END LOOP;
END $$;
CREATE VIEW pgzx_trigger_view AS SELECT * FROM pgzx_trigger_context;
CREATE TRIGGER invalid INSTEAD OF UPDATE ON pgzx_trigger_view FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_write();
DO $$ BEGIN
  BEGIN UPDATE pgzx_trigger_view SET v=2; RAISE EXCEPTION 'INSTEAD NEW write accepted';
  EXCEPTION WHEN trigger_protocol_violated THEN NULL; END;
END $$;
CREATE FUNCTION pgzx_trigger_wrong_result() RETURNS integer AS '$libdir/pgzx_unit','pgzx_trigger_proceed' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_wrong_arity(integer) RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_proceed' LANGUAGE C;
DO $$ BEGIN
  BEGIN PERFORM pgzx_trigger_wrong_result(); RAISE EXCEPTION 'non-trigger return accepted';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  BEGIN PERFORM pgzx_trigger_wrong_arity(1); RAISE EXCEPTION 'trigger SQL arguments accepted';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  BEGIN PERFORM pgzx_trigger_proceed(); RAISE EXCEPTION 'non-trigger context accepted';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTriggerContext' THEN RAISE; END IF;
  END;
END $$;
CREATE FUNCTION pgzx_trigger_invalid() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_continued() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE DOMAIN pgzx_trigger_positive AS integer CHECK(VALUE > 0);
CREATE TABLE pgzx_trigger_invalid(mode integer,v text,gone integer,n numeric(3,0),g integer GENERATED ALWAYS AS(mode+1) STORED,
  d pgzx_trigger_positive,required integer NOT NULL CHECK(required>=0),b bytea);
ALTER TABLE pgzx_trigger_invalid DROP COLUMN gone;
INSERT INTO pgzx_trigger_invalid(mode,n,d,required,b) VALUES(99,1,1,1,decode('00ff','hex'));
CREATE TRIGGER invalid BEFORE INSERT OR UPDATE ON pgzx_trigger_invalid FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_invalid();
CREATE TEMP TABLE pgzx_trigger_recovery_probe(n integer);
DO $$
DECLARE mode integer; operation text; expected text; command text;
BEGIN
  FOR mode IN 0..23 LOOP
    expected := (ARRAY['42804','42804','42703','42703','42703','42703','42804','42804','42804','42804','42804',
      '42804','42804','22004','23502','23514','22021','22P02','22012','XX000','22P02','22P02','22023','22P02'])[mode+1];
    FOREACH operation IN ARRAY ARRAY['insert','update'] LOOP
      command := CASE operation WHEN 'insert' THEN format('INSERT INTO pgzx_trigger_invalid(mode,n,d,required,b) VALUES(%s,1,1,1,decode(''00ff'',''hex''))',mode)
        ELSE format('UPDATE pgzx_trigger_invalid SET mode=%s',mode) END;
      BEGIN EXECUTE command; RAISE EXCEPTION 'invalid trigger access/error accepted: % %',operation,mode;
      EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE IS DISTINCT FROM expected THEN RAISE; END IF;
        IF mode IN (17,20,21,23) AND SQLERRM IS DISTINCT FROM 'invalid input syntax for type numeric: "invalid trigger numeric"' THEN RAISE; END IF;
        IF mode=18 AND SQLERRM IS DISTINCT FROM 'division by zero' THEN RAISE; END IF;
        IF mode=19 AND SQLERRM IS DISTINCT FROM 'Unexpected error: TriggerCallbackFailed' THEN RAISE; END IF;
      END;
      IF pgzx_trigger_cleaned() IS NOT TRUE OR pgzx_trigger_continued() IS NOT FALSE THEN RAISE EXCEPTION 'trigger cleanup/control transition differs'; END IF;
      IF (SELECT count(*) FROM pgzx_trigger_invalid) <> 1 OR (SELECT t.mode FROM pgzx_trigger_invalid t) <> 99 THEN
        RAISE EXCEPTION 'failed trigger persisted a row';
      END IF;
      UPDATE pgzx_trigger_invalid SET mode=99;
    END LOOP;
  END LOOP;
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_trigger_invalid() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_log() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_continued() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_trigger_parent_recovered() RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TEMP TABLE pgzx_trigger_fault(mode integer);
CREATE TEMP TABLE pgzx_trigger_recovery_probe(n integer);
CREATE TRIGGER fault BEFORE INSERT ON pgzx_trigger_fault FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_invalid();
CREATE TEMP TABLE pgzx_trigger_recovery_control(mode integer,should_rethrow boolean);
INSERT INTO pgzx_trigger_recovery_control VALUES(17,false);
CREATE FUNCTION pg_temp.pgzx_trigger_recover(fault_mode integer DEFAULT 17,should_rethrow boolean DEFAULT false) RETURNS integer LANGUAGE plpgsql AS $$
BEGIN
  BEGIN INSERT INTO pgzx_trigger_fault VALUES(fault_mode);
  EXCEPTION WHEN invalid_text_representation THEN
    IF should_rethrow THEN RAISE; END IF;
    RETURN 9;
  END;
  RAISE EXCEPTION 'expected nested trigger error';
END $$;
CREATE FUNCTION pg_temp.pgzx_trigger_log_recover() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE fault_mode integer; rethrow boolean;
BEGIN
  SELECT c.mode,c.should_rethrow INTO fault_mode,rethrow FROM pgzx_trigger_recovery_control c;
  PERFORM pg_temp.pgzx_trigger_recover(fault_mode,rethrow);
  RETURN NEW;
END $$;
CREATE TABLE pgzx_trigger_log(event text,timing text,level text,old_n integer,new_n integer);
CREATE TRIGGER recover BEFORE INSERT ON pgzx_trigger_log FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_trigger_log_recover();
CREATE TABLE pgzx_trigger_recovered(v integer);
CREATE TRIGGER logger AFTER INSERT ON pgzx_trigger_recovered FOR EACH ROW EXECUTE FUNCTION pgzx_trigger_log();
DO $$
DECLARE fault_mode integer; portals bigint;
BEGIN
  SELECT count(*) INTO portals FROM pg_cursors;
  FOREACH fault_mode IN ARRAY ARRAY[17,20,21,23] LOOP
    UPDATE pgzx_trigger_recovery_control SET mode=fault_mode;
    INSERT INTO pgzx_trigger_recovered VALUES(fault_mode);
    IF pgzx_trigger_cleaned() IS NOT TRUE OR pgzx_trigger_continued() IS NOT FALSE THEN RAISE EXCEPTION 'nested recovered trigger skipped error guards/cleanup'; END IF;
    IF pgzx_trigger_parent_recovered() <> 42 THEN RAISE EXCEPTION 'nested recovery poisoned parent SPI operations'; END IF;
  END LOOP;
  IF (SELECT count(*) FROM pgzx_trigger_recovered) <> 4 OR (SELECT count(*) FROM pgzx_trigger_log) <> 4
     OR EXISTS(SELECT FROM pgzx_trigger_fault) OR EXISTS(SELECT FROM pgzx_trigger_recovery_probe)
     OR (SELECT count(*) FROM pg_cursors) <> portals THEN RAISE EXCEPTION 'nested recovery rows or portal cleanup differ'; END IF;
  UPDATE pgzx_trigger_recovery_control SET mode=17,should_rethrow=true;
  BEGIN INSERT INTO pgzx_trigger_recovered VALUES(999); RAISE EXCEPTION 'genuine nested rethrow swallowed';
  EXCEPTION WHEN invalid_text_representation THEN
    IF SQLERRM IS DISTINCT FROM 'invalid input syntax for type numeric: "invalid trigger numeric"' THEN RAISE; END IF;
  END;
  IF pgzx_trigger_cleaned() IS NOT TRUE OR EXISTS(SELECT FROM pgzx_trigger_recovered WHERE v=999)
     OR EXISTS(SELECT FROM pgzx_trigger_log WHERE new_n=999) THEN RAISE EXCEPTION 'genuine rethrow skipped cleanup/rollback'; END IF;
  UPDATE pgzx_trigger_recovery_control SET should_rethrow=false;
  INSERT INTO pgzx_trigger_recovered VALUES(100);
  IF pgzx_trigger_parent_recovered() <> 42 OR (SELECT count(*) FROM pgzx_trigger_recovered) <> 5
     OR (SELECT count(*) FROM pgzx_trigger_log) <> 5 OR (SELECT count(*) FROM pg_cursors) <> portals THEN
    RAISE EXCEPTION 'recovery after genuine rethrow failed';
  END IF;
END $$;
ROLLBACK;
-- Qualified enum labels through handwritten SQL functions, sets, aggregates and triggers.
BEGIN;
CREATE SCHEMA a;
CREATE SCHEMA b;
CREATE TYPE a.mood AS ENUM ('ok','sad','surprised');
CREATE TYPE b.mood AS ENUM ('sad','ok');
CREATE DOMAIN a.mood_domain AS a.mood;
CREATE FUNCTION pgzx_named_calls() RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_echo(a.mood) RETURNS a.mood AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_domain(a.mood_domain) RETURNS a.mood AS '$libdir/pgzx_unit','pgzx_named_echo' LANGUAGE C;
CREATE FUNCTION pgzx_named_array(a.mood[]) RETURNS a.mood[] AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_set(a.mood) RETURNS SETOF a.mood AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_row(a.mood,a.mood[]) RETURNS TABLE(mood a.mood,moods a.mood[]) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_empty() RETURNS SETOF a.mood AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_step(a.mood,a.mood) RETURNS a.mood AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_named_final(a.mood) RETURNS a.mood AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_named_last(a.mood) (SFUNC=pgzx_named_step,STYPE=a.mood,FINALFUNC=pgzx_named_final);
CREATE FUNCTION pgzx_named_trigger() RETURNS trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TABLE pgzx_named_target(mood a.mood,moods a.mood[]);
CREATE TRIGGER named BEFORE INSERT ON pgzx_named_target FOR EACH ROW EXECUTE FUNCTION pgzx_named_trigger();
DO $$
BEGIN
  IF pgzx_named_echo('sad')::text IS DISTINCT FROM 'sad' OR pgzx_named_echo('ok')::text IS DISTINCT FROM 'ok'
     OR pgzx_named_echo(NULL) IS NOT NULL OR pgzx_named_domain(NULL) IS NOT NULL
     OR pgzx_named_domain('sad')::text IS DISTINCT FROM 'sad'
     OR pgzx_named_array('[0:2]={sad,NULL,ok}'::a.mood[]) IS DISTINCT FROM '[0:2]={sad,NULL,ok}'::a.mood[]
     OR pgzx_named_array(NULL) IS NOT NULL
     OR (SELECT array_agg(v::text ORDER BY v::text) FROM pgzx_named_set('sad') v) IS DISTINCT FROM ARRAY['sad',NULL]::text[]
     OR (SELECT count(*) FROM pgzx_named_set(NULL) v WHERE v IS NULL) <> 2
     OR (SELECT count(*) FROM pgzx_named_empty()) <> 0
     OR (SELECT mood::text FROM pgzx_named_row('sad',ARRAY['ok',NULL]::a.mood[])) IS DISTINCT FROM 'sad'
     OR (SELECT moods FROM pgzx_named_row(NULL,ARRAY['ok',NULL]::a.mood[])) IS DISTINCT FROM ARRAY['ok',NULL]::a.mood[]
     OR (SELECT pgzx_named_last(v ORDER BY n)::text FROM (VALUES (1,'ok'::a.mood),(2,NULL),(3,'sad')) t(n,v)) IS DISTINCT FROM 'sad'
  THEN RAISE EXCEPTION 'enum labels, arrays, sets or aggregate differ from SQL literals'; END IF;
END $$;
SET LOCAL search_path TO b,a,public;
DO $$
BEGIN
  IF public.pgzx_named_echo('sad'::a.mood)::text IS DISTINCT FROM 'sad'
     OR public.pgzx_named_array(ARRAY['ok',NULL]::a.mood[]) IS DISTINCT FROM ARRAY['ok',NULL]::a.mood[]
  THEN RAISE EXCEPTION 'enum identity followed search_path'; END IF;
END $$;
SET LOCAL search_path TO public;
INSERT INTO pgzx_named_target VALUES ('sad',ARRAY['sad',NULL]::a.mood[]),(NULL,NULL);
DO $$
BEGIN
  IF (SELECT count(*) FROM pgzx_named_target WHERE mood::text='ok' AND moods IS NOT DISTINCT FROM ARRAY['sad',NULL]::a.mood[]) <> 1
     OR (SELECT count(*) FROM pgzx_named_target WHERE mood IS NULL AND moods IS NULL) <> 1
  THEN RAISE EXCEPTION 'enum trigger read/write differs'; END IF;
END $$;
CREATE FUNCTION pgzx_named_bad_arg(b.mood) RETURNS a.mood AS '$libdir/pgzx_unit','pgzx_named_echo' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_result(a.mood) RETURNS b.mood AS '$libdir/pgzx_unit','pgzx_named_echo' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_domain(a.mood) RETURNS a.mood_domain AS '$libdir/pgzx_unit','pgzx_named_echo' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_array_arg(b.mood[]) RETURNS a.mood[] AS '$libdir/pgzx_unit','pgzx_named_array' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_array_result(a.mood[]) RETURNS b.mood[] AS '$libdir/pgzx_unit','pgzx_named_array' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_set(a.mood) RETURNS SETOF b.mood AS '$libdir/pgzx_unit','pgzx_named_set' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_set_arg(b.mood) RETURNS SETOF a.mood AS '$libdir/pgzx_unit','pgzx_named_set' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_empty() RETURNS SETOF b.mood AS '$libdir/pgzx_unit','pgzx_named_empty' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_row(a.mood,a.mood[]) RETURNS TABLE(mood a.mood,moods b.mood[]) AS '$libdir/pgzx_unit','pgzx_named_row' LANGUAGE C;
CREATE FUNCTION pgzx_named_bad_step(a.mood,b.mood) RETURNS a.mood AS '$libdir/pgzx_unit','pgzx_named_step' LANGUAGE C;
CREATE AGGREGATE pgzx_named_bad_last(b.mood) (SFUNC=pgzx_named_bad_step,STYPE=a.mood,FINALFUNC=pgzx_named_final,INITCOND='ok');
CREATE FUNCTION pgzx_named_bad_final(a.mood) RETURNS b.mood AS '$libdir/pgzx_unit','pgzx_named_final' LANGUAGE C;
CREATE AGGREGATE pgzx_named_bad_final_last(a.mood) (SFUNC=pgzx_named_step,STYPE=a.mood,FINALFUNC=pgzx_named_bad_final,INITCOND='ok');
DO $$
DECLARE command text; before_calls integer;
BEGIN
  FOREACH command IN ARRAY ARRAY[
    'SELECT pgzx_named_bad_arg(NULL)',
    'SELECT pgzx_named_bad_arg(''sad'')',
    'SELECT pgzx_named_bad_result(NULL)',
    'SELECT pgzx_named_bad_result(''sad'')',
    'SELECT pgzx_named_bad_domain(NULL)',
    'SELECT pgzx_named_bad_domain(''sad'')',
    'SELECT pgzx_named_bad_array_arg(NULL)',
    'SELECT pgzx_named_bad_array_arg(ARRAY[''sad'']::b.mood[])',
    'SELECT pgzx_named_bad_array_result(NULL)',
    'SELECT pgzx_named_bad_array_result(ARRAY[''sad'']::a.mood[])',
    'SELECT * FROM pgzx_named_bad_set(NULL)',
    'SELECT * FROM pgzx_named_bad_set(''sad'')',
    'SELECT * FROM pgzx_named_bad_set_arg(NULL)',
    'SELECT * FROM pgzx_named_bad_empty()',
    'SELECT * FROM pgzx_named_bad_row(NULL,NULL)',
    'SELECT pgzx_named_bad_last(NULL::b.mood)',
    'SELECT pgzx_named_bad_final_last(v) FROM (SELECT NULL::a.mood v WHERE false) t'
  ] LOOP
    before_calls := pgzx_named_calls();
    BEGIN EXECUTE command; RAISE EXCEPTION 'named declaration mismatch accepted: %',command;
    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
    IF pgzx_named_calls() <> before_calls THEN RAISE EXCEPTION 'callback entered before type validation: %',command; END IF;
  END LOOP;
  FOREACH command IN ARRAY ARRAY[
    'SELECT pgzx_named_echo(''surprised'')',
    'SELECT pgzx_named_array(ARRAY[''surprised'']::a.mood[])',
    'SELECT * FROM pgzx_named_set(''surprised'')'
  ] LOOP
    before_calls := pgzx_named_calls();
    BEGIN EXECUTE command; RAISE EXCEPTION 'unknown enum label accepted';
    EXCEPTION WHEN invalid_text_representation THEN
      IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: UnknownEnumLabel' THEN RAISE; END IF;
    END;
    IF pgzx_named_calls() <> before_calls THEN RAISE EXCEPTION 'callback entered before label validation'; END IF;
  END LOOP;
END $$;
CREATE TABLE pgzx_named_wrong_target(mood b.mood,moods a.mood[]);
CREATE TRIGGER named BEFORE INSERT ON pgzx_named_wrong_target FOR EACH ROW EXECUTE FUNCTION pgzx_named_trigger();
CREATE TABLE pgzx_named_wrong_array(mood a.mood,moods b.mood[]);
CREATE TRIGGER named BEFORE INSERT ON pgzx_named_wrong_array FOR EACH ROW EXECUTE FUNCTION pgzx_named_trigger();
DO $$
BEGIN
  BEGIN INSERT INTO pgzx_named_wrong_target VALUES(NULL,NULL); RAISE EXCEPTION 'wrong trigger enum NULL accepted';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  BEGIN INSERT INTO pgzx_named_wrong_array VALUES(NULL,NULL); RAISE EXCEPTION 'wrong trigger enum array NULL accepted';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
END $$;
ROLLBACK;

-- Named records use native composite Datums; named SETOF expands attributes.
BEGIN;
CREATE SCHEMA a;
CREATE SCHEMA b;
CREATE TYPE a.pair AS (n integer,t text);
CREATE TYPE b.pair AS (n integer,t text);
CREATE TYPE a.other_pair AS (n integer,t text);
CREATE TYPE a.box AS (pair a.pair);
CREATE TYPE a.mood AS ENUM ('ok','sad','surprised');
CREATE TYPE a.basket AS (pair a.pair,mood a.mood,texts text[],bytes bytea,json jsonb,number numeric);
CREATE DOMAIN a.pair_domain AS a.pair;
CREATE FUNCTION pgzx_composite_calls() RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_echo(a.pair) RETURNS a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_domain(a.pair_domain) RETURNS a.pair AS '$libdir/pgzx_unit','pgzx_composite_echo' LANGUAGE C;
CREATE FUNCTION pgzx_composite_basket(a.basket) RETURNS a.basket AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_set(a.pair) RETURNS SETOF a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_empty() RETURNS SETOF a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_field(a.pair) RETURNS TABLE(pair a.pair,ordinal integer) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_one_field(a.pair) RETURNS TABLE(pair a.pair) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_expired() RETURNS a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_changed(integer) RETURNS SETOF a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_nested_changed(boolean) RETURNS SETOF a.box AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_composite_borrowed_set() RETURNS SETOF a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE TABLE a.toasted(v a.pair);
ALTER TABLE a.toasted ALTER v SET STORAGE EXTERNAL;
INSERT INTO a.toasted VALUES(ROW(7,repeat('z',65536)));
DO $$
BEGIN
  -- Casts to text distinguish a present all-NULL tuple from SQL NULL.
  IF pgzx_composite_echo(ROW(NULL,NULL))::text IS DISTINCT FROM '(,)'
     OR pgzx_composite_echo(NULL)::text IS DISTINCT FROM NULL::text
     OR pgzx_composite_domain(ROW(7,'first'))::text IS DISTINCT FROM '(7,first)'
     OR pgzx_composite_domain(NULL)::text IS DISTINCT FROM NULL::text
     OR (SELECT length((pgzx_composite_echo(v)).t) FROM a.toasted) IS DISTINCT FROM 65536
     OR (SELECT array_agg(n ORDER BY n) FROM pgzx_composite_set(ROW(7,'first'))) IS DISTINCT FROM ARRAY[7,9]
     OR (SELECT count(*) FROM pgzx_composite_empty()) <> 0
     OR (SELECT count(*) FROM (SELECT pgzx_composite_set(ROW(7,'first')) p) r WHERE (p).n IN (7,9)) <> 2
     OR (SELECT pair::text FROM pgzx_composite_field(ROW(NULL,NULL)) WHERE ordinal=1) IS DISTINCT FROM '(,)'
     OR (SELECT pair::text FROM pgzx_composite_field(ROW(7,'first')) WHERE ordinal=2) IS DISTINCT FROM NULL::text
     OR (SELECT n FROM pgzx_composite_one_field(ROW(7,'first'))) IS DISTINCT FROM 7
     OR (SELECT array_agg(pair::text ORDER BY pair::text) FROM pgzx_composite_nested_changed(false))
          IS DISTINCT FROM ARRAY['(7,first)',NULL]::text[]
     OR (pgzx_composite_basket(ROW(ROW(7,'first')::a.pair,'sad',ARRAY['first',NULL,'last'],decode('00ff00','hex'),'{"x":1}',9007199254740993.0100))).texts
          IS DISTINCT FROM ARRAY['first',NULL,'last']
  THEN RAISE EXCEPTION 'named composite round trip or SETOF layout differs'; END IF;
END $$;
CREATE FUNCTION pgzx_composite_bad_arg(b.pair) RETURNS a.pair AS '$libdir/pgzx_unit','pgzx_composite_echo' LANGUAGE C;
CREATE FUNCTION pgzx_composite_bad_schema(a.pair) RETURNS b.pair AS '$libdir/pgzx_unit','pgzx_composite_echo' LANGUAGE C;
CREATE FUNCTION pgzx_composite_bad_name(a.pair) RETURNS a.other_pair AS '$libdir/pgzx_unit','pgzx_composite_echo' LANGUAGE C;
CREATE FUNCTION pgzx_composite_bad_domain(a.pair) RETURNS a.pair_domain AS '$libdir/pgzx_unit','pgzx_composite_echo' LANGUAGE C;
CREATE FUNCTION pgzx_composite_bad_empty() RETURNS SETOF b.pair AS '$libdir/pgzx_unit','pgzx_composite_empty' LANGUAGE C;
CREATE FUNCTION pgzx_composite_bad_field(a.pair) RETURNS TABLE(pair b.pair,ordinal integer) AS '$libdir/pgzx_unit','pgzx_composite_field' LANGUAGE C;
CREATE FUNCTION pgzx_composite_bad_record() RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_composite_empty' LANGUAGE C;
DO $$
DECLARE command text; before_calls integer := pgzx_composite_calls();
BEGIN
  FOREACH command IN ARRAY ARRAY[
    'SELECT pgzx_composite_bad_arg(NULL)', 'SELECT pgzx_composite_bad_arg(ROW(7,''first''))',
    'SELECT pgzx_composite_bad_schema(NULL)', 'SELECT pgzx_composite_bad_name(NULL)',
    'SELECT pgzx_composite_bad_domain(NULL)', 'SELECT pgzx_composite_bad_domain(ROW(7,''first''))',
    'SELECT * FROM pgzx_composite_bad_empty()', 'SELECT pgzx_composite_bad_empty()',
    'SELECT * FROM pgzx_composite_bad_field(NULL)',
    'SELECT * FROM pgzx_composite_bad_record() AS r(n integer,t varchar(3))'
  ] LOOP
    BEGIN EXECUTE command; RAISE EXCEPTION 'bad composite declaration accepted: %',command;
    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
    IF pgzx_composite_calls() <> before_calls THEN RAISE EXCEPTION 'composite callback entered before validation'; END IF;
  END LOOP;
  BEGIN PERFORM pgzx_composite_expired(); RAISE EXCEPTION 'expired record accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM * FROM pgzx_composite_borrowed_set(); RAISE EXCEPTION 'expired SETOF record accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM pgzx_composite_basket(ROW(NULL,'surprised',NULL,NULL,NULL,NULL)); RAISE EXCEPTION 'unknown nested enum accepted';
  EXCEPTION WHEN invalid_text_representation THEN NULL; END;
  IF pgzx_composite_calls() <> before_calls THEN RAISE EXCEPTION 'nested codec error entered callback'; END IF;
END $$;
DROP TABLE a.toasted;
DO $$ BEGIN
  BEGIN PERFORM * FROM pgzx_composite_changed(0); RAISE EXCEPTION 'changed named layout bypassed NULL output gate';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  BEGIN PERFORM * FROM pgzx_composite_changed(1); RAISE EXCEPTION 'replaced named identity bypassed NULL output gate';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  BEGIN PERFORM * FROM pgzx_composite_nested_changed(true); RAISE EXCEPTION 'replaced named child bypassed retained descriptor NULL output gate';
  EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
END $$;
DO $$
DECLARE command text; before_calls integer := pgzx_composite_calls();
BEGIN
  -- Ordinary transactional DDL exercises the resolver before NULL and empty SRF.
  FOREACH command IN ARRAY ARRAY[
    'ALTER TYPE a.pair RENAME ATTRIBUTE t TO label',
    'ALTER TYPE a.pair ALTER ATTRIBUTE n TYPE bigint',
    'ALTER TYPE a.pair DROP ATTRIBUTE t',
    'ALTER TYPE a.pair ADD ATTRIBUTE extra integer'
  ] LOOP
    BEGIN
      EXECUTE command;
      BEGIN PERFORM pgzx_composite_echo(NULL); RAISE EXCEPTION 'NULL bypassed composite layout';
      EXCEPTION WHEN datatype_mismatch THEN NULL; END;
      BEGIN PERFORM * FROM pgzx_composite_empty(); RAISE EXCEPTION 'empty SRF bypassed composite layout';
      EXCEPTION WHEN datatype_mismatch THEN NULL; END;
      IF pgzx_composite_calls() <> before_calls THEN RAISE EXCEPTION 'bad layout entered callback'; END IF;
      RAISE EXCEPTION 'rollback fixture' USING ERRCODE='Z0001';
    EXCEPTION WHEN SQLSTATE 'Z0001' THEN NULL; END;
  END LOOP;
END $$;
ROLLBACK;

-- Custom base types: explicit bytes, typed shell I/O, and independent literals.
BEGIN;
SET LOCAL client_min_messages = error;
CREATE SCHEMA a;
CREATE SCHEMA b;
CREATE TYPE a.token;
CREATE FUNCTION a.token_in(cstring) RETURNS a.token AS '$libdir/pgzx_unit','pgzx_token_in' LANGUAGE C STRICT;
CREATE FUNCTION a.token_out(a.token) RETURNS cstring AS '$libdir/pgzx_unit','pgzx_token_out' LANGUAGE C STRICT;
CREATE TYPE a.token (INPUT=a.token_in, OUTPUT=a.token_out, INTERNALLENGTH=4, ALIGNMENT=int4);
CREATE TYPE a.packet;
CREATE FUNCTION a.packet_in(cstring) RETURNS a.packet AS '$libdir/pgzx_unit','pgzx_packet_in' LANGUAGE C STRICT;
CREATE FUNCTION a.packet_out(a.packet) RETURNS cstring AS '$libdir/pgzx_unit','pgzx_packet_out' LANGUAGE C STRICT;
CREATE TYPE a.packet (INPUT=a.packet_in, OUTPUT=a.packet_out, INTERNALLENGTH=variable, ALIGNMENT=double, STORAGE=extended);
CREATE DOMAIN a.token_domain AS a.token;
CREATE TYPE b.token AS ENUM ('wrong');
CREATE TYPE a.parcel AS (token a.token,packets a.packet[]);
CREATE TYPE a.envelope AS (parcel a.parcel);
CREATE FUNCTION pgzx_custom_token(a.token) RETURNS a.token AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_custom_packet(a.packet) RETURNS a.packet AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_custom_token_value(a.token) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_custom_packet_length(a.packet) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_custom_envelope(a.envelope) RETURNS a.envelope AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_custom_uuid(uuid) RETURNS uuid AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_custom_expired() RETURNS a.packet AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_custom_bad_length() RETURNS uuid AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_custom_decode_error(text) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION custom_domain(a.token_domain) RETURNS a.token AS '$libdir/pgzx_unit','pgzx_custom_token' LANGUAGE C;
CREATE TABLE a.toasted(v a.packet);
ALTER TABLE a.toasted ALTER v SET STORAGE EXTERNAL;
INSERT INTO a.toasted VALUES (repeat('00ff10a5',8192)::a.packet),('a10b00ff');
DO $$
BEGIN
  IF pgzx_custom_token_value('305419896') IS DISTINCT FROM 305419896
     OR pgzx_custom_token_value('-19088743') IS DISTINCT FROM -19088743
     OR pgzx_custom_token('16909060')::text IS DISTINCT FROM '16909060'
     OR a.token_out('305419896')::text IS DISTINCT FROM '305419896'
     OR a.token_in('-19088743')::text IS DISTINCT FROM '-19088743'
     OR pgzx_custom_token(NULL) IS NOT NULL OR custom_domain(NULL) IS NOT NULL
     OR custom_domain('305419896')::text IS DISTINCT FROM '305419896'
     OR pgzx_custom_packet(NULL) IS NOT NULL
     OR pgzx_custom_packet('00ff10a5')::text IS DISTINCT FROM '00ff10a5'
     OR pgzx_custom_packet('')::text IS DISTINCT FROM ''
     OR a.packet_out('a10b00ff')::text IS DISTINCT FROM 'a10b00ff'
     OR (SELECT max(pgzx_custom_packet_length(pgzx_custom_packet(v))) FROM a.toasted) IS DISTINCT FROM 32768
     OR (SELECT min(pgzx_custom_packet_length(pgzx_custom_packet(v))) FROM a.toasted) IS DISTINCT FROM 4
     OR pgzx_custom_uuid('01234567-89ab-cdef-1032-547698badcfe')::text IS DISTINCT FROM '01234567-89ab-cdef-1032-547698badcfe'
     OR ((pgzx_custom_envelope(ROW(ROW('305419896',ARRAY['a10b00ff',NULL]::a.packet[])::a.parcel))).parcel).packets[1]::text IS DISTINCT FROM 'a10b00ff'
     OR ((pgzx_custom_envelope(ROW(ROW('-19088743',ARRAY['a10b00ff',NULL]::a.packet[])::a.parcel))).parcel).token::text IS DISTINCT FROM '-19088743'
  THEN RAISE EXCEPTION 'custom base type literal, FMGR, or nested layout differs'; END IF;
END $$;
CREATE FUNCTION custom_bad_arg(b.token) RETURNS a.token AS '$libdir/pgzx_unit','pgzx_custom_token' LANGUAGE C;
CREATE FUNCTION custom_bad_result(a.token) RETURNS a.token_domain AS '$libdir/pgzx_unit','pgzx_custom_token' LANGUAGE C;
CREATE FUNCTION custom_bad_input(text) RETURNS a.token AS '$libdir/pgzx_unit','pgzx_token_in' LANGUAGE C STRICT;
CREATE FUNCTION custom_bad_output(a.token) RETURNS text AS '$libdir/pgzx_unit','pgzx_token_out' LANGUAGE C STRICT;
CREATE FUNCTION custom_nonstrict_in(cstring) RETURNS a.token AS '$libdir/pgzx_unit','pgzx_token_in' LANGUAGE C;
CREATE FUNCTION custom_nonstrict_out(a.token) RETURNS cstring AS '$libdir/pgzx_unit','pgzx_token_out' LANGUAGE C;
DO $$
DECLARE command text;
BEGIN
  FOREACH command IN ARRAY ARRAY[
    'SELECT custom_bad_arg(NULL)', 'SELECT custom_bad_arg(''wrong'')',
    'SELECT custom_bad_result(NULL)', 'SELECT custom_bad_result(''305419896'')',
    'SELECT custom_bad_input(''305419896'')', 'SELECT custom_bad_output(''305419896'')',
    'SELECT custom_nonstrict_in(''305419896'')', 'SELECT custom_nonstrict_out(''305419896'')'
  ] LOOP
    BEGIN EXECUTE command; RAISE EXCEPTION 'bad custom signature accepted: %',command;
    EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
  END LOOP;
  FOR i IN 1..10 LOOP
    BEGIN PERFORM a.token_in('not-an-integer'); RAISE EXCEPTION 'invalid token accepted';
    EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END;
    BEGIN PERFORM a.token_in('2147483648'); RAISE EXCEPTION 'token overflow accepted';
    EXCEPTION WHEN SQLSTATE '22003' THEN NULL; END;
    BEGIN PERFORM a.packet_in('zz'); RAISE EXCEPTION 'invalid packet accepted';
    EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END;
    BEGIN PERFORM a.packet_in('a'); RAISE EXCEPTION 'odd packet accepted';
    EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END;
    IF pgzx_custom_token_value('305419896') IS DISTINCT FROM 305419896 THEN RAISE EXCEPTION 'repeated custom errors corrupted state'; END IF;
  END LOOP;
  BEGIN PERFORM pgzx_custom_bad_length(); RAISE EXCEPTION 'wrong fixed byte length accepted';
  EXCEPTION WHEN SQLSTATE '22P03' THEN NULL; END;
  BEGIN PERFORM pgzx_custom_decode_error('native bytes'); RAISE EXCEPTION 'decode hook error swallowed';
  EXCEPTION WHEN SQLSTATE '22P03' THEN NULL; END;
  BEGIN PERFORM pgzx_custom_expired(); RAISE EXCEPTION 'expired custom bytes accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
END $$;
ROLLBACK;
