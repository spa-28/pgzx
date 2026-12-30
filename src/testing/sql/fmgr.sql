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
CREATE FUNCTION pgzx_partial_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C PARALLEL SAFE;
CREATE FUNCTION pgzx_partial_merge(bigint,bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C PARALLEL SAFE;
CREATE FUNCTION pgzx_partial_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C PARALLEL SAFE;
CREATE AGGREGATE pgzx_partial_sum(integer) (SFUNC=pgzx_partial_step,STYPE=bigint,COMBINEFUNC=pgzx_partial_merge,FINALFUNC=pgzx_partial_final,PARALLEL=SAFE);
CREATE FUNCTION pgzx_partial_text_step(text,text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C PARALLEL SAFE;
CREATE FUNCTION pgzx_partial_text_merge(text,text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C PARALLEL SAFE;
CREATE FUNCTION pgzx_partial_text_final(text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C PARALLEL SAFE;
CREATE AGGREGATE pgzx_partial_max(text) (SFUNC=pgzx_partial_text_step,STYPE=text,COMBINEFUNC=pgzx_partial_text_merge,FINALFUNC=pgzx_partial_text_final,PARALLEL=SAFE);
DO $$
BEGIN
  IF (SELECT pgzx_partial_sum(x) FROM (SELECT NULL::integer x WHERE false) v) IS DISTINCT FROM
       (SELECT sum(x) FROM (SELECT NULL::integer x WHERE false) v)
     OR (SELECT pgzx_partial_sum(x) FROM (VALUES (NULL::integer),(NULL)) v(x)) IS DISTINCT FROM
       (SELECT sum(x) FROM (VALUES (NULL::integer),(NULL)) v(x))
     OR (SELECT pgzx_partial_sum(x) FROM (VALUES (1),(NULL),(4)) v(x)) IS DISTINCT FROM
       (SELECT sum(x) FROM (VALUES (1),(NULL),(4)) v(x))
     OR EXISTS (SELECT FROM (SELECT g,pgzx_partial_sum(x) got,sum(x) expected FROM
       (VALUES (1,1),(1,NULL),(1,4),(2,NULL),(2,NULL),(3,-7),(3,2)) v(g,x) GROUP BY g) checks WHERE got IS DISTINCT FROM expected)
     OR EXISTS (SELECT FROM (SELECT g,pgzx_partial_max(x) got,max(x) expected FROM
       (VALUES (1,'alpha'::text),(1,NULL),(1,'zebra'),(2,NULL),(2,'beta')) v(g,x) GROUP BY g) checks WHERE got IS DISTINCT FROM expected)
  THEN RAISE EXCEPTION 'parallel aggregate SQL state differs'; END IF;
END $$;
CREATE FUNCTION pgzx_partial_wrong_step(bigint,text) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_partial_step' LANGUAGE C;
CREATE AGGREGATE pgzx_partial_wrong(text) (SFUNC=pgzx_partial_wrong_step,STYPE=bigint,COMBINEFUNC=pgzx_partial_merge,FINALFUNC=pgzx_partial_final);
DO $$
DECLARE q text;
BEGIN
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_partial_step(NULL,NULL)','SELECT pgzx_partial_merge(NULL,NULL)','SELECT pgzx_partial_final(NULL)'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'direct partial support call accepted: %',q;
    EXCEPTION WHEN feature_not_supported THEN
      IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlAggregateContext' THEN RAISE; END IF;
    END;
  END LOOP;
  BEGIN PERFORM pgzx_partial_wrong('not an integer'); RAISE EXCEPTION 'wrong partial declaration accepted';
  EXCEPTION WHEN datatype_mismatch THEN NULL; END;
END $$;
CREATE TABLE pgzx_partial_input(x integer);
INSERT INTO pgzx_partial_input SELECT CASE WHEN i%97=0 THEN NULL ELSE i END FROM generate_series(1,100000) i;
ANALYZE pgzx_partial_input;
SET LOCAL max_parallel_workers_per_gather=2;
SET LOCAL min_parallel_table_scan_size=0;
SET LOCAL parallel_setup_cost=0;
SET LOCAL parallel_tuple_cost=0;
SELECT pgzx_partial_sum(x) FROM pgzx_partial_input;
ROLLBACK;

BEGIN;
CREATE FUNCTION pgzx_managed_step(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_managed_merge(internal,internal) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_managed_final(internal) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_managed_serial(internal) RETURNS bytea AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_managed_deserial(bytea,internal) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE AGGREGATE pgzx_managed_sum(integer) (SFUNC=pgzx_managed_step,STYPE=internal,COMBINEFUNC=pgzx_managed_merge,FINALFUNC=pgzx_managed_final,SERIALFUNC=pgzx_managed_serial,DESERIALFUNC=pgzx_managed_deserial,PARALLEL=SAFE);
CREATE FUNCTION pgzx_managed_fail_step(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_managed_error(integer) (SFUNC=pgzx_managed_fail_step,STYPE=internal,FINALFUNC=pgzx_managed_final);
CREATE FUNCTION pgzx_managed_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_managed_wrong_step(internal,text) RETURNS internal AS '$libdir/pgzx_unit','pgzx_managed_step' LANGUAGE C;
CREATE AGGREGATE pgzx_managed_wrong(text) (SFUNC=pgzx_managed_wrong_step,STYPE=internal,FINALFUNC=pgzx_managed_final);
CREATE FUNCTION pgzx_managed_wrong_final(internal) RETURNS text AS '$libdir/pgzx_unit','pgzx_managed_final' LANGUAGE C;
CREATE AGGREGATE pgzx_managed_wrong_result(integer) (SFUNC=pgzx_managed_step,STYPE=internal,FINALFUNC=pgzx_managed_wrong_final);
CREATE FUNCTION pgzx_managed_direct_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_managed_step' LANGUAGE C;
CREATE FUNCTION pgzx_managed_direct_merge(bigint,bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_managed_merge' LANGUAGE C;
CREATE FUNCTION pgzx_managed_direct_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_managed_final' LANGUAGE C;
CREATE FUNCTION pgzx_managed_direct_serial(bigint) RETURNS bytea AS '$libdir/pgzx_unit','pgzx_managed_serial' LANGUAGE C;
CREATE FUNCTION pgzx_managed_direct_deserial(bytea,bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_managed_deserial' LANGUAGE C;
DO $$
DECLARE q text; mode integer; attempt integer; code text;
BEGIN
  IF (SELECT pgzx_managed_sum(x) FROM (SELECT NULL::integer x WHERE false) v) IS NOT NULL
     OR (SELECT pgzx_managed_sum(x) FROM (VALUES (NULL::integer),(NULL)) v(x)) IS NOT NULL
     OR EXISTS (SELECT FROM (SELECT g,pgzx_managed_sum(x) got,sum(x) expected FROM
       (VALUES (1,1),(1,NULL),(1,4),(2,NULL),(2,NULL),(3,-7),(3,2)) v(g,x) GROUP BY GROUPING SETS ((g),())) checks WHERE got IS DISTINCT FROM expected)
  THEN RAISE EXCEPTION 'managed groups, NULL or empty state differs'; END IF;
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_managed_direct_step(NULL,NULL)','SELECT pgzx_managed_direct_merge(NULL,NULL)',
      'SELECT pgzx_managed_direct_final(NULL)','SELECT pgzx_managed_direct_serial(1)','SELECT pgzx_managed_direct_deserial(decode(''37'',''hex''),0)',
      'SELECT pgzx_managed_sum(x) OVER () FROM (VALUES (1)) v(x)'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'inappropriate managed support call accepted: %',q;
    EXCEPTION WHEN feature_not_supported THEN
      IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlAggregateContext' THEN RAISE; END IF;
    END;
  END LOOP;
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_managed_wrong(NULL::text)','SELECT pgzx_managed_wrong_result(1)'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'invalid managed metadata accepted: %',q;
    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
  END LOOP;
  FOR attempt IN 1..4 LOOP
    FOR mode IN 0..4 LOOP
      code := (ARRAY['XX000','22P02','22012','22P02','22P02'])[mode+1];
      BEGIN PERFORM pgzx_managed_error(mode); RAISE EXCEPTION 'missing managed callback error';
      EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM code THEN RAISE; END IF; END;
      IF pgzx_managed_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'managed callback skipped Zig defer'; END IF;
      IF (SELECT pgzx_managed_sum(x) FROM (VALUES (1),(NULL),(4)) v(x)) IS DISTINCT FROM 5::bigint
      THEN RAISE EXCEPTION 'managed recovery failed'; END IF;
    END LOOP;
  END LOOP;
END $$;
CREATE TABLE pgzx_managed_input(x integer);
INSERT INTO pgzx_managed_input SELECT CASE WHEN i%97=0 THEN NULL ELSE i END FROM generate_series(1,20000) i;
ANALYZE pgzx_managed_input;
SET LOCAL max_parallel_workers_per_gather=2;
SET LOCAL min_parallel_table_scan_size=0;
SET LOCAL parallel_setup_cost=0;
SET LOCAL parallel_tuple_cost=0;
DO $$ BEGIN
  IF (SELECT pgzx_managed_sum(x) FROM pgzx_managed_input) IS DISTINCT FROM (SELECT sum(x) FROM pgzx_managed_input)
  THEN RAISE EXCEPTION 'managed partial sum differs'; END IF;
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
  IF got IS NOT NULL OR (SELECT v FROM pgzx_trigger_rows) IS DISTINCT FROM 5 THEN RAISE EXCEPTION 'UPDATE skip differs'; END IF;
  UPDATE pgzx_trigger_rows SET v=20;
  IF (SELECT v FROM pgzx_trigger_rows) IS DISTINCT FROM 21 THEN RAISE EXCEPTION 'UPDATE replacement differs'; END IF;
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
     OR (SELECT array_agg(pair::text) FROM pgzx_composite_field(ROW(7,'first')) WHERE ordinal=2) IS DISTINCT FROM ARRAY[NULL]::text[]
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

BEGIN;
CREATE FUNCTION pgzx_stream_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_repeat(text,integer) RETURNS SETOF text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_failing(integer) RETURNS SETOF text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_factory_failure() RETURNS SETOF integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_borrowed() RETURNS SETOF jsonb AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_nullable(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_reset() RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_counts() RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_growth() RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$
BEGIN
  PERFORM pgzx_stream_reset();
  PERFORM pgzx_stream_series(100000) LIMIT 1;
  IF pgzx_stream_counts() IS DISTINCT FROM '1/1/1' THEN RAISE EXCEPTION 'LIMIT counts: %',pgzx_stream_counts(); END IF;
  PERFORM pgzx_stream_reset();
  IF (SELECT array_agg(v) IS NOT DISTINCT FROM ARRAY[2,NULL,0] FROM pgzx_stream_series(3) v) IS NOT TRUE THEN RAISE EXCEPTION 'NULL row confused with EOF'; END IF;
  IF pgzx_stream_counts() IS DISTINCT FROM '1/4/1' THEN RAISE EXCEPTION 'exhaustion counts: %',pgzx_stream_counts(); END IF;
  PERFORM pgzx_stream_reset();
  PERFORM pgzx_stream_series(0);
  IF pgzx_stream_counts() IS DISTINCT FROM '1/1/1' THEN RAISE EXCEPTION 'empty counts: %',pgzx_stream_counts(); END IF;
  PERFORM pgzx_stream_reset();
  PERFORM pgzx_stream_series(1), pgzx_stream_series(3);
  IF pgzx_stream_counts() IS DISTINCT FROM '2/6/2' THEN RAISE EXCEPTION 'instance counts: %',pgzx_stream_counts(); END IF;
  PERFORM pgzx_stream_reset();
  PERFORM n, pgzx_stream_series(n) FROM (VALUES (0),(1),(2)) s(n);
  IF pgzx_stream_counts() IS DISTINCT FROM '3/6/3' THEN RAISE EXCEPTION 'rescan counts: %',pgzx_stream_counts(); END IF;
  IF EXISTS (SELECT FROM pgzx_stream_nullable(NULL)) THEN RAISE EXCEPTION 'non-strict NULL factory'; END IF;
END $$;
CREATE FUNCTION pgzx_stream_wrong_result(integer) RETURNS SETOF text AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C;
CREATE FUNCTION pgzx_stream_wrong_input(text) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C;
CREATE FUNCTION pgzx_stream_wrong_arity() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C;
CREATE FUNCTION pgzx_stream_not_set(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C;
CREATE FUNCTION pgzx_stream_strict(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_nullable' LANGUAGE C STRICT;
CREATE DOMAIN pgzx_stream_positive AS integer CHECK (VALUE > 0);
CREATE FUNCTION pgzx_stream_domain(integer) RETURNS SETOF pgzx_stream_positive AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C;
CREATE FUNCTION pgzx_stream_from_domain(pgzx_stream_positive) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C;
DO $$
DECLARE q text;
BEGIN
  PERFORM pgzx_stream_reset();
  FOREACH q IN ARRAY ARRAY[
    'SELECT * FROM pgzx_stream_wrong_result(0)', 'SELECT pgzx_stream_wrong_result(0)',
    'SELECT * FROM pgzx_stream_wrong_input(NULL)', 'SELECT pgzx_stream_wrong_input(NULL)',
    'SELECT * FROM pgzx_stream_wrong_arity()', 'SELECT pgzx_stream_wrong_arity()',
    'SELECT pgzx_stream_not_set(0)', 'SELECT * FROM pgzx_stream_strict(1)', 'SELECT pgzx_stream_strict(1)',
    'SELECT * FROM pgzx_stream_domain(0)', 'SELECT pgzx_stream_domain(0)'
  ] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'invalid stream declaration accepted: %',q;
    EXCEPTION WHEN SQLSTATE '42804' THEN NULL; END;
    IF pgzx_stream_counts() IS DISTINCT FROM '0/0/0' THEN RAISE EXCEPTION 'validation entered factory: %',q; END IF;
  END LOOP;
  IF (SELECT array_agg(v) FROM pgzx_stream_from_domain(3) v) IS DISTINCT FROM ARRAY[2,NULL,0] THEN RAISE EXCEPTION 'input domain rejected'; END IF;
  BEGIN PERFORM pgzx_stream_series(NULL); RAISE EXCEPTION 'required NULL accepted'; EXCEPTION WHEN SQLSTATE '22004' THEN NULL; END;
END $$;
DO $$
DECLARE mode integer; q text; expected text; message text; counts text; kind integer;
BEGIN
  FOR mode IN 0..7 LOOP
    -- A caught numeric error still wins over EOF, fallback state or a new Zig error.
    kind := CASE WHEN mode >= 4 THEN 1 ELSE mode END;
    expected := (ARRAY['XX000','22P02','22021','22012'])[kind+1];
    message := (ARRAY['Unexpected error: StreamCallbackFailed','invalid input syntax for type numeric: "invalid stream numeric"',
      'SQL conversion failed: InvalidSqlText','division by zero'])[kind+1];
    counts := CASE mode WHEN 6 THEN '1/0/1' WHEN 7 THEN '1/0/0' ELSE '1/2/1' END;
    FOREACH q IN ARRAY ARRAY[format('SELECT * FROM pgzx_stream_failing(%s)',mode),format('SELECT pgzx_stream_failing(%s)',mode)] LOOP
      PERFORM pgzx_stream_reset();
      BEGIN EXECUTE q; RAISE EXCEPTION 'stream error swallowed';
      EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM expected OR SQLERRM IS DISTINCT FROM message THEN RAISE; END IF; END;
      IF pgzx_stream_counts() IS DISTINCT FROM counts THEN RAISE EXCEPTION 'error cleanup counts for mode %: %',mode,pgzx_stream_counts(); END IF;
      IF (SELECT count(*) FROM pgzx_stream_series(2)) <> 2 THEN RAISE EXCEPTION 'stream failed after error'; END IF;
    END LOOP;
  END LOOP;
  PERFORM pgzx_stream_reset();
  BEGIN PERFORM pgzx_stream_factory_failure(); RAISE EXCEPTION 'factory error swallowed';
  EXCEPTION WHEN SQLSTATE 'XX000' THEN IF SQLERRM IS DISTINCT FROM 'Unexpected error: StreamFactoryFailed' THEN RAISE; END IF; END;
  IF pgzx_stream_counts() IS DISTINCT FROM '1/0/0' THEN RAISE EXCEPTION 'failed factory deinitialized: %',pgzx_stream_counts(); END IF;
  PERFORM pgzx_stream_reset();
  BEGIN PERFORM pgzx_stream_borrowed(); RAISE EXCEPTION 'borrowed JSONB accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  IF pgzx_stream_counts() IS DISTINCT FROM '1/1/1' THEN RAISE EXCEPTION 'borrowed cleanup counts: %',pgzx_stream_counts(); END IF;
  IF (SELECT count(*) FROM pgzx_stream_series(2)) <> 2 THEN RAISE EXCEPTION 'stream failed after borrowed error'; END IF;
END $$;
CREATE TEMP TABLE pgzx_stream_toast(c text,x text);
ALTER TABLE pgzx_stream_toast ALTER c SET STORAGE MAIN;
ALTER TABLE pgzx_stream_toast ALTER c SET COMPRESSION pglz;
ALTER TABLE pgzx_stream_toast ALTER x SET STORAGE EXTERNAL;
INSERT INTO pgzx_stream_toast VALUES(repeat('x',65536),repeat('x',65536));
CREATE FUNCTION pgzx_stream_storage(text) RETURNS integer AS '$libdir/pgzx_unit','pgzx_storage_kind' LANGUAGE C STRICT;
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pgzx_stream_toast WHERE pgzx_stream_storage(c)=2 AND pgzx_stream_storage(x)=3) THEN RAISE EXCEPTION 'TOAST fixture not toasted'; END IF;
  PERFORM pgzx_stream_reset();
  IF (SELECT sum(length(v)) FROM pgzx_stream_repeat(repeat('x',65536),128) v) IS DISTINCT FROM 8388608::bigint
     OR (SELECT sum(length(v)) FROM (SELECT pgzx_stream_repeat(c,128) v FROM pgzx_stream_toast) t) IS DISTINCT FROM 8388608::bigint
     OR (SELECT sum(length(v)) FROM (SELECT pgzx_stream_repeat(x,128) v FROM pgzx_stream_toast) t) IS DISTINCT FROM 8388608::bigint THEN
    RAISE EXCEPTION 'copied TOAST input or repeated output differs';
  END IF;
  IF pgzx_stream_counts() IS DISTINCT FROM '3/387/3' OR pgzx_stream_growth() > 65536 THEN RAISE EXCEPTION 'multi-call growth or cleanup: %',pgzx_stream_counts(); END IF;
END $$;
ROLLBACK;

-- Gate only the opt-in fixtures. CI checks the decision, never supplies it.
CREATE FUNCTION pg_temp.pgzx_test_disposable() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
\set pgzx_disposable false
SELECT pg_temp.pgzx_test_disposable() AS pgzx_disposable \gset
\getenv pgzx_expected PGZX_EXPECT_DISPOSABLE
\if :{?pgzx_expected}
SELECT 1 / (:'pgzx_disposable'::boolean = :'pgzx_expected'::boolean)::int AS marker_matches \gset
\endif
-- Stream physical layouts: scalar OUT, expanded named values and real records.
\if :pgzx_disposable
BEGIN;
CREATE FUNCTION pgzx_stream_disposable() RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$ BEGIN PERFORM pgzx_stream_disposable(); END $$;
CREATE SCHEMA a;
CREATE TYPE a.pair AS (n integer,t text);
CREATE TYPE a.stream_box AS (p a.pair);
CREATE TYPE a.stream_positional AS (n integer,t text);
CREATE TYPE a.stream_bad AS (n integer,label varchar(8));
CREATE TYPE a.stream_dropped AS (n integer,label text,extra text);
ALTER TYPE a.stream_dropped DROP ATTRIBUTE extra;
CREATE FUNCTION pgzx_stream_reset() RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_counts() RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_table(integer) RETURNS TABLE(n integer,label text) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_one(integer) RETURNS TABLE(n integer) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_pair(a.pair) RETURNS SETOF a.pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_wrapped(a.pair) RETURNS TABLE(p a.pair) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_record(a.pair) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_stream_wrapped' LANGUAGE C;
CREATE FUNCTION pgzx_stream_nested(a.pair,text[]) RETURNS TABLE(p a.pair,texts text[]) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_box(a.stream_box) RETURNS SETOF a.stream_box AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_changed(integer) RETURNS SETOF a.stream_box AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_changed_factory(integer) RETURNS SETOF a.stream_box AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_changed_fields(integer) RETURNS SETOF record AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_positional(boolean) RETURNS SETOF a.stream_positional AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_changed_out(integer) RETURNS TABLE(p a.pair) AS '$libdir/pgzx_unit','pgzx_stream_changed_fields' LANGUAGE C;
CREATE FUNCTION pgzx_stream_borrowed_fields() RETURNS TABLE(p a.pair,texts text[]) AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_bad(integer) RETURNS SETOF a.stream_bad AS '$libdir/pgzx_unit','pgzx_stream_table' LANGUAGE C;
CREATE FUNCTION pgzx_stream_dropped(integer) RETURNS SETOF a.stream_dropped AS '$libdir/pgzx_unit','pgzx_stream_table' LANGUAGE C;
CREATE FUNCTION pgzx_stream_bad_record(integer) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_stream_table' LANGUAGE C;
DO $$
BEGIN
  IF (SELECT array_agg(n ORDER BY n) FROM pgzx_stream_table(2)) IS DISTINCT FROM ARRAY[0,1]
     OR (SELECT array_agg(label ORDER BY n) FROM pgzx_stream_table(2)) IS DISTINCT FROM ARRAY[NULL,'first']::text[]
     OR (SELECT array_agg(label ORDER BY label) FROM (SELECT (pgzx_stream_table(2)).label AS label) t) IS DISTINCT FROM ARRAY['first',NULL]::text[]
     OR (SELECT count(*) FROM pgzx_stream_table(0)) <> 0
     OR (SELECT array_agg(n) FROM pgzx_stream_one(1)) IS DISTINCT FROM ARRAY[1,1]
     OR (SELECT array_agg(n) FROM (SELECT pgzx_stream_one(1) n) t) IS DISTINCT FROM ARRAY[1,1]
     OR (SELECT count(*) FROM (SELECT pgzx_stream_one(NULL) n) t WHERE n IS NOT DISTINCT FROM NULL) <> 2 THEN
    RAISE EXCEPTION 'table/scalar OUT physical values differ';
  END IF;
  IF (SELECT array_agg(n) FROM pgzx_stream_pair(ROW(7,'first')::a.pair)) IS DISTINCT FROM ARRAY[7,7]
     OR (SELECT array_agg(t) FROM pgzx_stream_pair(ROW(7,'first')::a.pair)) IS DISTINCT FROM ARRAY['first','first']
     OR (SELECT array_agg(n) FROM pgzx_stream_wrapped(ROW(7,'first')::a.pair)) IS DISTINCT FROM ARRAY[7,7]
     OR (SELECT array_agg(p) FROM pgzx_stream_record(ROW(7,'first')) AS r(p a.pair)) IS DISTINCT FROM ARRAY[ROW(7,'first')::a.pair,ROW(7,'first')::a.pair] THEN
    RAISE EXCEPTION 'expanded composite or one-column record differs';
  END IF;
  IF (SELECT count(*) FROM (SELECT pgzx_stream_pair(ROW(NULL,NULL)) p) t WHERE p IS DISTINCT FROM NULL) <> 2
     OR (SELECT count(*) FROM (SELECT pgzx_stream_pair(NULL) p) t WHERE p IS NOT DISTINCT FROM NULL) <> 2
     OR (SELECT count(*) FROM (SELECT pgzx_stream_wrapped(ROW(NULL,NULL)) p) t WHERE p IS DISTINCT FROM NULL) <> 2
     OR (SELECT count(*) FROM (SELECT pgzx_stream_wrapped(NULL) p) t WHERE p IS NOT DISTINCT FROM NULL) <> 2
     OR (SELECT count(*) FROM pgzx_stream_record(ROW(NULL,NULL)) AS r(p a.pair) WHERE p IS DISTINCT FROM NULL) <> 2
     OR (SELECT count(*) FROM pgzx_stream_record(NULL) AS r(p a.pair) WHERE p IS NOT DISTINCT FROM NULL) <> 2 THEN
    RAISE EXCEPTION 'SQL NULL confused with all-null composite fields';
  END IF;
  IF (SELECT count(*) FROM (SELECT pgzx_stream_box(ROW(ROW(7,'first')::a.pair)) b) t WHERE (b).p IS NOT DISTINCT FROM ROW(7,'first')::a.pair) <> 2
     OR (SELECT count(*) FROM (SELECT pgzx_stream_box(NULL) b) t WHERE b IS NOT DISTINCT FROM NULL) <> 2 THEN
    RAISE EXCEPTION 'optional nested named value differs';
  END IF;
END $$;
CREATE TEMP TABLE pgzx_stream_nested_toast(p a.pair,texts text[]);
ALTER TABLE pgzx_stream_nested_toast ALTER p SET STORAGE EXTERNAL;
ALTER TABLE pgzx_stream_nested_toast ALTER texts SET STORAGE EXTERNAL;
INSERT INTO pgzx_stream_nested_toast VALUES(ROW(7,repeat('x',65536)),ARRAY['first',NULL,repeat('x',65536)]);
DO $$
BEGIN
  IF (SELECT count(*) FROM pgzx_stream_nested_toast t, LATERAL pgzx_stream_nested(t.p,t.texts) r
      WHERE r.p IS NOT DISTINCT FROM t.p AND r.texts IS NOT DISTINCT FROM t.texts) <> 2
     OR (SELECT count(*) FROM pgzx_stream_nested_toast t, LATERAL (SELECT pgzx_stream_nested(t.p,t.texts) r) v
         WHERE (r).p IS NOT DISTINCT FROM t.p AND (r).texts IS NOT DISTINCT FROM t.texts) <> 2 THEN
    RAISE EXCEPTION 'retained composite or nested text array changed after requests';
  END IF;
END $$;
DO $$
DECLARE q text;
BEGIN
  FOREACH q IN ARRAY ARRAY[
    'SELECT * FROM pgzx_stream_bad(0)', 'SELECT pgzx_stream_bad(0)',
    'SELECT * FROM pgzx_stream_dropped(0)', 'SELECT pgzx_stream_dropped(0)',
    'SELECT * FROM pgzx_stream_bad_record(0) AS r(n integer,label varchar(8))',
    'SELECT * FROM pgzx_stream_bad_record(0) AS r(n integer,label integer)',
    'SELECT * FROM pgzx_stream_bad_record(0) AS r(n integer)',
    'SELECT * FROM pgzx_stream_record(NULL) AS r(p text)'
  ] LOOP
    PERFORM pgzx_stream_reset();
    BEGIN EXECUTE q; RAISE EXCEPTION 'invalid stream layout accepted: %',q;
    EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
    IF pgzx_stream_counts() IS DISTINCT FROM '0/0/0' THEN RAISE EXCEPTION 'bad layout entered factory/next: %',q; END IF;
  END LOOP;
  BEGIN PERFORM pgzx_stream_borrowed_fields(); RAISE EXCEPTION 'borrowed composite field accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: BorrowedResult' THEN RAISE; END IF; END;
END $$;
DO $$
DECLARE mode integer; q text;
BEGIN
  FOR mode IN 0..1 LOOP
    FOREACH q IN ARRAY ARRAY[format('SELECT pgzx_stream_changed(%s)',mode),format('SELECT * FROM pgzx_stream_changed(%s)',mode)] LOOP
      PERFORM pgzx_stream_reset();
      BEGIN EXECUTE q; RAISE EXCEPTION 'stale nested layout accepted even for NULL';
      EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
      IF pgzx_stream_counts() IS DISTINCT FROM '1/1/0' THEN RAISE EXCEPTION 'stale layout callback counts: %',pgzx_stream_counts(); END IF;
    END LOOP;
    FOREACH q IN ARRAY ARRAY[format('SELECT pgzx_stream_changed_factory(%s)',mode),format('SELECT * FROM pgzx_stream_changed_factory(%s)',mode)] LOOP
      PERFORM pgzx_stream_reset();
      BEGIN EXECUTE q; RAISE EXCEPTION 'factory-side stale layout reached next';
      EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
      IF pgzx_stream_counts() IS DISTINCT FROM '1/0/0' THEN RAISE EXCEPTION 'bad factory layout entered next: %',pgzx_stream_counts(); END IF;
    END LOOP;
    FOREACH q IN ARRAY ARRAY[format('SELECT * FROM pgzx_stream_changed_fields(%s) AS r(p a.pair)',mode),
      format('SELECT pgzx_stream_changed_out(%s)',mode),format('SELECT * FROM pgzx_stream_changed_out(%s)',mode)] LOOP
      PERFORM pgzx_stream_reset();
      BEGIN EXECUTE q; RAISE EXCEPTION 'stale NULL/borrowed field accepted';
      EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
      IF pgzx_stream_counts() IS DISTINCT FROM '1/1/0' THEN RAISE EXCEPTION 'stale field callback counts: %',pgzx_stream_counts(); END IF;
    END LOOP;
  END LOOP;
END $$;
CREATE TYPE a.stream_encoded AS (t text, b bytea);
CREATE FUNCTION pgzx_stream_encoded(boolean) RETURNS SETOF a.stream_encoded AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_stream_named_encoded(boolean) RETURNS SETOF a.stream_encoded AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$
DECLARE f text; q text; good boolean;
BEGIN
  FOREACH f IN ARRAY ARRAY['pgzx_stream_encoded','pgzx_stream_named_encoded'] LOOP
    FOREACH q IN ARRAY ARRAY[format('SELECT %I(true) LIMIT 1',f),format('SELECT * FROM %I(true) LIMIT 1',f)] LOOP
      BEGIN EXECUTE q; RAISE EXCEPTION 'encoder changed the output descriptor: %',q;
      EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
    END LOOP;
    EXECUTE format('SELECT t=''example'' AND b=''ok''::bytea FROM %I(false)', f) INTO STRICT good;
    IF good IS DISTINCT FROM true THEN RAISE EXCEPTION 'bad stream after encoder failure: %',f; END IF;
  END LOOP;
END $$;
CREATE TYPE a.flag AS ENUM ('ok');
CREATE TYPE a.inner_pair AS (e a.flag, b bytea);
CREATE TYPE a.outer_pair AS (i a.inner_pair, b bytea);
CREATE FUNCTION pgzx_stream_nested_encoder(integer) RETURNS SETOF a.outer_pair AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_nested_scalar(integer) RETURNS a.outer_pair AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$
DECLARE q text; original oid := 'a.flag'::regtype;
BEGIN
  FOR mode IN 1..3 LOOP
    FOREACH q IN ARRAY ARRAY['SELECT pgzx_nested_scalar($1)', 'SELECT pgzx_stream_nested_encoder($1) LIMIT 1',
                            'SELECT * FROM pgzx_stream_nested_encoder($1) LIMIT 1'] LOOP
      CONTINUE WHEN mode = 3 AND q = 'SELECT pgzx_nested_scalar($1)'; -- factory only
      BEGIN EXECUTE q USING mode; RAISE EXCEPTION 'nested enum replacement accepted: %, mode %',q,mode;
      EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
    END LOOP;
    IF to_regtype('a.flag')::oid IS DISTINCT FROM original OR (SELECT (i).e::text FROM pgzx_stream_nested_encoder(0)) IS DISTINCT FROM 'ok' THEN
      RAISE EXCEPTION 'nested encoder recovery failed';
    END IF;
  END LOOP;
END $$;
DO $$
DECLARE in_factory boolean; q text;
BEGIN
  FOREACH in_factory IN ARRAY ARRAY[false,true] LOOP
    FOREACH q IN ARRAY ARRAY[format('SELECT pgzx_stream_positional(%L) LIMIT 1',in_factory),
      format('SELECT * FROM pgzx_stream_positional(%L) LIMIT 1',in_factory)] LOOP
      PERFORM pgzx_stream_reset();
      BEGIN EXECUTE q; RAISE EXCEPTION 'changed native positional descriptor accepted';
      EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
      IF pgzx_stream_counts() IS DISTINCT FROM (CASE WHEN in_factory THEN '1/0/0' ELSE '1/1/0' END) THEN
        RAISE EXCEPTION 'native positional layout callback counts: %',pgzx_stream_counts();
      END IF;
    END LOOP;
  END LOOP;
END $$;
ROLLBACK;
\endif

-- SQL-4C: PostgreSQL selects the branch and owns inverse restart/replay.
BEGIN;
CREATE FUNCTION pgzx_win_add(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_final(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_enter(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_leave(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_reset(boolean) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
CREATE FUNCTION pgzx_win_count(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
CREATE AGGREGATE pgzx_win(integer) (SFUNC=pgzx_win_add,STYPE=integer,FINALFUNC=pgzx_win_final,MSFUNC=pgzx_win_enter,MINVFUNC=pgzx_win_leave,MSTYPE=integer);
DO $$
DECLARE restart boolean; differences bigint;
BEGIN
  FOREACH restart IN ARRAY ARRAY[false,true] LOOP
    PERFORM pgzx_win_reset(restart);
    WITH v AS (SELECT i,i AS x FROM generate_series(1,8) i),
      w AS (SELECT i,pgzx_win(x) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM v)
    SELECT count(*) INTO differences FROM w WHERE got IS DISTINCT FROM (SELECT sum(x) FROM v WHERE v.i BETWEEN w.i-2 AND w.i);
    IF differences <> 0 OR pgzx_win_count(0) <> 0 OR pgzx_win_count(1) <= 0 OR pgzx_win_count(2) <= 0
       OR pgzx_win_count(3) <> restart::integer OR pgzx_win_count(4) <> restart::integer THEN
      RAISE EXCEPTION 'moving values, branch, applied inverse or retained-row replay differs';
    END IF;
  END LOOP;
  PERFORM pgzx_win_reset(false);
  IF (SELECT pgzx_win(x) FROM (VALUES (1),(NULL),(4)) v(x)) IS DISTINCT FROM 5
     OR (SELECT pgzx_win(x) FROM (SELECT 1 x WHERE false) v) IS NOT NULL
     OR (SELECT pgzx_win(x) FROM (VALUES (NULL::integer),(NULL)) v(x)) IS NOT NULL
     OR pgzx_win_count(0) <= 0 OR pgzx_win_count(1) <> 0 THEN RAISE EXCEPTION 'plain NULL/empty sum differs'; END IF;
END $$;
DO $$
DECLARE frame text; predicate text; differences bigint;
BEGIN
  FOR frame,predicate IN SELECT * FROM (VALUES
    ('ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW','v.i BETWEEN w.i-2 AND w.i'),
    ('ORDER BY i ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING','v.i BETWEEN w.i-2 AND w.i-1'),
    ('ORDER BY i ROWS CURRENT ROW','v.i=w.i'),
    ('ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW EXCLUDE CURRENT ROW','v.i BETWEEN w.i-2 AND w.i-1'),
    ('ORDER BY k RANGE BETWEEN 1 PRECEDING AND CURRENT ROW','v.k BETWEEN w.k-1 AND w.k'),
    ('ORDER BY k GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW','v.k BETWEEN w.k-1 AND w.k'),
    ('ORDER BY k RANGE BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE GROUP','v.k=w.k-1'),
    ('ORDER BY k GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE TIES','v.k=w.k-1 OR v.i=w.i')
  ) cases(f,p) LOOP
    EXECUTE format('WITH v AS (SELECT i,(i-1)/2 k,x FROM (VALUES (1,1),(2,NULL),(3,2),(4,0),(5,5),(6,NULL),(7,-3),(8,8)) t(i,x)),
      w AS (SELECT i,k,pgzx_win(x) OVER (%s) got FROM v)
      SELECT count(*) FROM w WHERE got IS DISTINCT FROM (SELECT sum(x) FROM v WHERE %s)',frame,predicate) INTO differences;
    IF differences <> 0 THEN RAISE EXCEPTION 'frame recomputation differs: %',frame; END IF;
  END LOOP;
  WITH v AS (SELECT i,i%2 p,i x FROM generate_series(1,16) i),
    w AS (SELECT i,p,pgzx_win(x) OVER (PARTITION BY p ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) a,
      pgzx_win(x) OVER (PARTITION BY p ORDER BY i ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) b FROM v)
  SELECT count(*) INTO differences FROM w WHERE a IS DISTINCT FROM (SELECT sum(x) FROM v WHERE v.p=w.p AND v.i BETWEEN w.i-4 AND w.i)
    OR b IS DISTINCT FROM (SELECT sum(x) FROM v WHERE v.p=w.p AND v.i BETWEEN w.i AND w.i+2);
  IF differences <> 0 THEN RAISE EXCEPTION 'partitions or simultaneous aggregates differ'; END IF;
  PERFORM pgzx_win_reset(false);
  IF (SELECT array_agg(got ORDER BY i) FROM (SELECT i,pgzx_win(x) FILTER (WHERE i%2=1)
      OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) got FROM (VALUES (1,1),(2,NULL),(3,3),(4,NULL),(5,5)) v(i,x)) w)
      IS DISTINCT FROM ARRAY[1,1,3,3,5] OR pgzx_win_count(2) <> 0 OR pgzx_win_count(3) <> 0 THEN
    RAISE EXCEPTION 'last included input must reset without inverse';
  END IF;
  IF (SELECT array_agg(got ORDER BY i) FROM (SELECT i,pgzx_win(x) FILTER (WHERE false)
      OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) got FROM (VALUES (1,1),(2,NULL),(3,3)) v(i,x)) w)
      IS DISTINCT FROM ARRAY[NULL,NULL,NULL]::integer[] THEN RAISE EXCEPTION 'fully filtered empty frames differ'; END IF;
END $$;
DO $$
DECLARE expression text; differences bigint;
BEGIN
  FOREACH expression IN ARRAY ARRAY['i','i + (random()*0)::integer','CASE WHEN i IN (SELECT 0) THEN 0 ELSE i END'] LOOP
    PERFORM pgzx_win_reset(false);
    EXECUTE format('WITH w AS (SELECT i,pgzx_win(%s) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM generate_series(1,8) i)
      SELECT count(*) FROM w WHERE got IS DISTINCT FROM (SELECT sum(x) FROM generate_series(greatest(1,w.i-2),w.i) x)',expression) INTO differences;
    IF differences <> 0 THEN RAISE EXCEPTION 'fallback values differ: %',expression; END IF;
    IF expression <> 'i' AND (pgzx_win_count(0) <= 0 OR pgzx_win_count(1) <> 0 OR pgzx_win_count(2) <> 0) THEN
      RAISE EXCEPTION 'volatile/subplan input did not use plain branch: %',expression;
    END IF;
  END LOOP;
  PERFORM pgzx_win_reset(false);
  IF EXISTS (SELECT FROM (SELECT pgzx_win(x) OVER () got FROM (VALUES (1),(NULL),(4)) v(x)) w WHERE got IS DISTINCT FROM 5)
     OR pgzx_win_count(0) <= 0 OR pgzx_win_count(1) <> 0 THEN RAISE EXCEPTION 'OVER () plain fallback differs'; END IF;
  PERFORM pgzx_win_reset(false);
  IF EXISTS (SELECT FROM (SELECT i,pgzx_win(i) OVER (ORDER BY i ROWS UNBOUNDED PRECEDING) got FROM generate_series(1,8) i) w
      WHERE got IS DISTINCT FROM (SELECT sum(x) FROM generate_series(1,w.i) x))
     OR pgzx_win_count(0) <= 0 OR pgzx_win_count(1) <> 0 THEN RAISE EXCEPTION 'cumulative plain fallback differs'; END IF;
  PERFORM pgzx_win_reset(false);
  PERFORM got FROM (SELECT pgzx_win(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM generate_series(1,100000) i) w LIMIT 2;
  IF pgzx_win_count(0) <> 0 OR pgzx_win_count(1) <= 0 OR pgzx_win_count(1) >= 100 THEN RAISE EXCEPTION 'early LIMIT consumed the partition'; END IF;
END $$;
CREATE FUNCTION pgzx_win_nullable_add(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_nullable_result(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_nullable_enter(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_nullable_leave(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_nullable_final(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_win_nullable(integer) (SFUNC=pgzx_win_nullable_add,STYPE=integer,FINALFUNC=pgzx_win_nullable_result,MSFUNC=pgzx_win_nullable_enter,MINVFUNC=pgzx_win_nullable_leave,MSTYPE=integer,MFINALFUNC=pgzx_win_nullable_final);
DO $$
BEGIN
  IF (SELECT pgzx_win_nullable(x) FROM (VALUES (1),(NULL),(4)) v(x)) IS DISTINCT FROM 5
     OR (SELECT pgzx_win_nullable(x) FROM (SELECT NULL::integer x WHERE false) v) IS NOT NULL
     OR (SELECT pgzx_win_nullable(x) FROM (VALUES (NULL::integer),(NULL)) v(x)) IS NOT NULL
     OR EXISTS (WITH v AS (SELECT * FROM (VALUES (1,NULL::integer),(2,NULL),(3,2),(4,0),(5,5),(6,NULL)) t(i,x)),
       w AS (SELECT i,pgzx_win_nullable(x) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) got FROM v)
       SELECT FROM w WHERE got IS DISTINCT FROM (SELECT sum(x) FROM v WHERE v.i BETWEEN w.i-1 AND w.i)) THEN
    RAISE EXCEPTION 'nullable plain result, non-null moving output or optional final differs';
  END IF;
END $$;
CREATE FUNCTION pgzx_win_wide_plain(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_combine(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_wide_result(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_wide_enter(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_wide_leave(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_wide_final(bigint) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_win_wide(integer) (SFUNC=pgzx_win_wide_plain,STYPE=integer,COMBINEFUNC=pgzx_win_combine,FINALFUNC=pgzx_win_wide_result,MSFUNC=pgzx_win_wide_enter,MINVFUNC=pgzx_win_wide_leave,MSTYPE=bigint,MFINALFUNC=pgzx_win_wide_final);
CREATE FUNCTION pgzx_win_text_add(text,text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_text_result(text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_text_enter(text,text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_text_leave(text,text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_text_final(text) RETURNS text AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_win_text(text) (SFUNC=pgzx_win_text_add,STYPE=text,FINALFUNC=pgzx_win_text_result,MSFUNC=pgzx_win_text_enter,MINVFUNC=pgzx_win_text_leave,MSTYPE=text,MFINALFUNC=pgzx_win_text_final);
CREATE TEMP TABLE pgzx_win_toast(i integer,x text);
ALTER TABLE pgzx_win_toast ALTER COLUMN x SET STORAGE EXTERNAL;
INSERT INTO pgzx_win_toast SELECT i,CASE WHEN i%7=0 THEN NULL ELSE repeat(i::text,2000) END FROM generate_series(1,1000) i;
DO $$
BEGIN
  IF EXISTS (WITH v AS (SELECT i FROM generate_series(1,30) i),
      w AS (SELECT i,pgzx_win_wide(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM v)
      SELECT FROM w WHERE got IS DISTINCT FROM (SELECT sum(i) FROM v WHERE v.i BETWEEN w.i-2 AND w.i)) THEN
    RAISE EXCEPTION 'independent states or optional moving final differs';
  END IF;
  IF EXISTS (WITH w AS (SELECT i,pgzx_win_text(x) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM pgzx_win_toast)
      SELECT FROM w WHERE got IS DISTINCT FROM (SELECT string_agg(x,'' ORDER BY i) FROM pgzx_win_toast v WHERE v.i BETWEEN w.i-2 AND w.i)) THEN
    RAISE EXCEPTION 'by-reference moving state differs';
  END IF;
END $$;
CREATE AGGREGATE pgzx_win_wrong_enter(integer) (SFUNC=pgzx_win_enter,STYPE=integer,INITCOND='0');
CREATE AGGREGATE pgzx_win_wrong_leave(integer) (SFUNC=pgzx_win_leave,STYPE=integer,INITCOND='0');
CREATE AGGREGATE pgzx_win_combine_probe(integer) (SFUNC=pgzx_win_combine,STYPE=integer,INITCOND='0');
CREATE FUNCTION pgzx_win_bad_inverse(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_win_leave' LANGUAGE C;
CREATE AGGREGATE pgzx_win_bad_inverse(integer) (SFUNC=pgzx_win_wide_enter,STYPE=bigint,FINALFUNC=pgzx_win_wide_final,MSFUNC=pgzx_win_wide_enter,MINVFUNC=pgzx_win_bad_inverse,MSTYPE=bigint,MFINALFUNC=pgzx_win_wide_final);
CREATE FUNCTION pgzx_win_bad_final(integer) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_final' LANGUAGE C;
CREATE AGGREGATE pgzx_win_bad_result(integer) (SFUNC=pgzx_win_add,STYPE=integer,FINALFUNC=pgzx_win_bad_final,MSFUNC=pgzx_win_enter,MINVFUNC=pgzx_win_leave,MSTYPE=integer,MFINALFUNC=pgzx_win_bad_final);
CREATE FUNCTION pgzx_win_bad_step(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_enter' LANGUAGE C STRICT;
CREATE AGGREGATE pgzx_win_bad_step(text) (SFUNC=pgzx_win_text_add,STYPE=text,FINALFUNC=pgzx_win_text_result,MSFUNC=pgzx_win_bad_step,MINVFUNC=pgzx_win_text_leave,MSTYPE=text,MFINALFUNC=pgzx_win_text_final);
CREATE FUNCTION pgzx_win_old_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_step' LANGUAGE C;
CREATE FUNCTION pgzx_win_old_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_final' LANGUAGE C;
CREATE AGGREGATE pgzx_win_old(integer) (SFUNC=pgzx_win_old_step,STYPE=bigint,FINALFUNC=pgzx_win_old_final);
CREATE FUNCTION pgzx_win_error_plain(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_error_result(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_error_enter(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_error_leave(integer,integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_win_error_final(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_win_fault(integer,integer) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
CREATE FUNCTION pgzx_win_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C VOLATILE;
CREATE AGGREGATE pgzx_win_error(integer) (SFUNC=pgzx_win_error_plain,STYPE=integer,FINALFUNC=pgzx_win_error_result,MSFUNC=pgzx_win_error_enter,MINVFUNC=pgzx_win_error_leave,MSTYPE=integer,MFINALFUNC=pgzx_win_error_final,INITCOND='0',MINITCOND='0');
CREATE AGGREGATE pgzx_win_wrong_final(integer) (SFUNC=pgzx_win_add,STYPE=integer,FINALFUNC=pgzx_win_error_final,INITCOND='0');
DO $$
DECLARE q text;
BEGIN
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_win_add(0,1)','SELECT pgzx_win_final(NULL)','SELECT pgzx_win_enter(0,1)',
      'SELECT pgzx_win_leave(3,1)','SELECT pgzx_win_wide_final(NULL)','SELECT pgzx_win_combine(0,1)',
      'SELECT pgzx_win_wrong_enter(1)','SELECT pgzx_win_wrong_leave(1)','SELECT pgzx_win_wrong_final(1)',
      'SELECT pgzx_win_combine_probe(i) OVER () FROM generate_series(1,3) i',
      'SELECT pgzx_win_old(i) OVER () FROM generate_series(1,3) i'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'wrong native context accepted: %',q;
    EXCEPTION WHEN SQLSTATE '0A000' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlAggregateContext' THEN RAISE; END IF; END;
  END LOOP;
  FOREACH q IN ARRAY ARRAY[
    'SELECT pgzx_win_bad_inverse(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i',
    'SELECT pgzx_win_bad_result(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i',
    'SELECT pgzx_win_bad_step(i::text) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i'
  ] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'wrong native OID accepted: %',q;
    EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
  END LOOP;
END $$;
DO $$
DECLARE role integer; mode integer; kind integer; expected text; message text;
BEGIN
  FOR role IN 1..3 LOOP
    FOR mode IN 0..5 LOOP
      -- The inverse catches the error as restart or replaces it with a Zig error.
      IF mode >= 4 AND role <> 2 THEN CONTINUE; END IF;
      kind := CASE WHEN mode >= 4 THEN 1 ELSE mode END;
      expected := (ARRAY['XX000','22P02','22012','22004'])[kind+1];
      message := (ARRAY['Unexpected error: MovingCallbackFailed','invalid input syntax for type numeric: "invalid moving numeric"',
        'division by zero','SQL conversion failed: UnexpectedNullValue'])[kind+1];
      PERFORM pgzx_win_fault(role,mode);
      BEGIN
        PERFORM pgzx_win_error(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i;
        RAISE EXCEPTION 'moving callback error swallowed: role %, mode %',role,mode;
      EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM expected OR SQLERRM IS DISTINCT FROM message THEN RAISE; END IF; END;
      IF pgzx_win_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'moving error skipped Zig cleanup'; END IF;
      PERFORM pgzx_win_fault(0,0);
      IF EXISTS (SELECT FROM (SELECT i,pgzx_win_error(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM generate_series(1,8) i) w
          WHERE got IS DISTINCT FROM (SELECT sum(x) FROM generate_series(greatest(1,w.i-2),w.i) x)) THEN RAISE EXCEPTION 'moving error recovery failed'; END IF;
    END LOOP;
  END LOOP;
END $$;
-- Managed moving state: NULL is a restart only from inverse, never an error fallback.
CREATE FUNCTION pgzx_buf_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_buf_result(bigint) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_buf_enter(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_buf_leave(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_buf_final(internal) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_buf_null(integer) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_buf(integer) (SFUNC=pgzx_buf_step,STYPE=bigint,FINALFUNC=pgzx_buf_result,MSFUNC=pgzx_buf_enter,MINVFUNC=pgzx_buf_leave,MSTYPE=internal,MFINALFUNC=pgzx_buf_final);
CREATE FUNCTION pgzx_mm_step(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_mm_final(internal) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_mm_enter(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_mm_leave(internal,integer) RETURNS internal AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_mm_total(internal) RETURNS bigint AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE AGGREGATE pgzx_mm(integer) (SFUNC=pgzx_mm_step,STYPE=internal,FINALFUNC=pgzx_mm_final,MSFUNC=pgzx_mm_enter,MINVFUNC=pgzx_mm_leave,MSTYPE=internal,MFINALFUNC=pgzx_mm_total);
CREATE AGGREGATE pgzx_buf_foreign(integer) (SFUNC=pgzx_mm_step,STYPE=internal,FINALFUNC=pgzx_mm_final,MSFUNC=pgzx_mm_enter,MINVFUNC=pgzx_buf_leave,MSTYPE=internal,MFINALFUNC=pgzx_mm_total);
CREATE FUNCTION pgzx_buf_bad_final(internal) RETURNS text AS '$libdir/pgzx_unit','pgzx_buf_final' LANGUAGE C;
CREATE FUNCTION pgzx_buf_bad_plain_final(bigint) RETURNS text AS '$libdir/pgzx_unit','pgzx_buf_result' LANGUAGE C;
CREATE AGGREGATE pgzx_buf_bad_result(integer) (SFUNC=pgzx_buf_step,STYPE=bigint,FINALFUNC=pgzx_buf_bad_plain_final,MSFUNC=pgzx_buf_enter,MINVFUNC=pgzx_buf_leave,MSTYPE=internal,MFINALFUNC=pgzx_buf_bad_final);
CREATE FUNCTION pgzx_buf_bad_enter(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_buf_enter' LANGUAGE C;
CREATE AGGREGATE pgzx_buf_bad_state(integer) (SFUNC=pgzx_buf_step,STYPE=bigint,MSFUNC=pgzx_buf_bad_enter,MINVFUNC=pgzx_win_wide_leave,MSTYPE=bigint);
CREATE FUNCTION pgzx_buf_strict_final(internal) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_buf_final' LANGUAGE C STRICT;
CREATE AGGREGATE pgzx_buf_bad_strict(integer) (SFUNC=pgzx_buf_step,STYPE=bigint,MSFUNC=pgzx_buf_enter,MINVFUNC=pgzx_buf_leave,MSTYPE=internal,MFINALFUNC=pgzx_buf_strict_final);
CREATE FUNCTION pgzx_buf_direct_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_buf_final' LANGUAGE C;
CREATE AGGREGATE pgzx_buf_wrong_step(integer) (SFUNC=pgzx_buf_enter,STYPE=internal,FINALFUNC=pgzx_buf_final);
CREATE AGGREGATE pgzx_buf_wrong_leave(integer) (SFUNC=pgzx_buf_leave,STYPE=internal,FINALFUNC=pgzx_buf_final);
DO $$
DECLARE role integer; mode integer; kind integer; expected text; message text; q text;
BEGIN
  FOR role IN 1..2 LOOP
    PERFORM pgzx_buf_null(role);
    BEGIN
      PERFORM pgzx_buf(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i;
      RAISE EXCEPTION 'managed moving NULL accepted: %',role;
    EXCEPTION WHEN SQLSTATE '22004' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: UnexpectedNullValue' THEN RAISE; END IF; END;
    PERFORM pgzx_buf_null(0);
  END LOOP;
  FOREACH q IN ARRAY ARRAY[
    'SELECT pgzx_buf_direct_final(NULL)', 'SELECT pgzx_buf_wrong_step(1)', 'SELECT pgzx_buf_wrong_leave(1)'
  ] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'managed moving wrong context accepted: %',q;
    EXCEPTION WHEN SQLSTATE '0A000' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlAggregateContext' THEN RAISE; END IF; END;
  END LOOP;
  FOREACH q IN ARRAY ARRAY[
    'SELECT pgzx_buf_foreign(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i',
    'SELECT pgzx_buf_bad_result(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i',
    'SELECT pgzx_buf_bad_state(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i',
    'SELECT pgzx_buf_bad_strict(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i'
  ] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'managed moving incompatible state or ABI accepted: %',q;
    EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
  END LOOP;
  FOR role IN 1..3 LOOP
    FOREACH mode IN ARRAY ARRAY[0,1,2,4,5] LOOP
      -- The managed inverse and final catch the error as restart/NULL or replace it.
      IF mode >= 4 AND role = 1 THEN CONTINUE; END IF;
      kind := CASE WHEN mode >= 4 THEN 1 ELSE mode END;
      expected := (ARRAY['XX000','22P02','22012'])[kind+1];
      message := (ARRAY['Unexpected error: MovingCallbackFailed','invalid input syntax for type numeric: "invalid moving numeric"','division by zero'])[kind+1];
      PERFORM pgzx_win_fault(role,mode);
      BEGIN
        PERFORM pgzx_buf(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM generate_series(1,8) i;
        RAISE EXCEPTION 'managed moving error became restart: role %, mode %',role,mode;
      EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM expected OR SQLERRM IS DISTINCT FROM message THEN RAISE; END IF; END;
      IF pgzx_win_cleaned() IS NOT TRUE THEN RAISE EXCEPTION 'managed moving skipped Zig cleanup'; END IF;
      PERFORM pgzx_win_fault(0,0);
      IF EXISTS (SELECT FROM (SELECT i,pgzx_buf(i) OVER w got,pgzx_mm(i) OVER w other,sum(i) OVER w expected FROM generate_series(1,8) i
          WINDOW w AS (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)) v WHERE got IS DISTINCT FROM v.expected OR other IS DISTINCT FROM v.expected)
        THEN RAISE EXCEPTION 'managed moving recovery or state separation failed'; END IF;
    END LOOP;
  END LOOP;
END $$;
ROLLBACK;
-- Event callbacks are database-wide: only the verified disposable backend may bind them.
\if :pgzx_disposable
BEGIN;
SET LOCAL client_min_messages = warning;
CREATE FUNCTION pgzx_event_disposable() RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
DO $$ BEGIN PERFORM pgzx_event_disposable(); END $$;
CREATE FUNCTION pgzx_event_reset() RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_count(integer) RETURNS integer AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_failure(integer) RETURNS void AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_cleaned() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_continued() RETURNS boolean AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_start() RETURNS event_trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_observe() RETURNS event_trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_fail() RETURNS event_trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_phase() RETURNS event_trigger AS '$libdir/pgzx_unit' LANGUAGE C;
CREATE FUNCTION pgzx_event_wrong_result() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_event_noop' LANGUAGE C;
CREATE FUNCTION pgzx_event_wrong_arg(integer) RETURNS event_trigger AS '$libdir/pgzx_unit','pgzx_event_noop' LANGUAGE C;
CREATE FUNCTION pgzx_event_wrong_set() RETURNS SETOF event_trigger AS '$libdir/pgzx_unit','pgzx_event_noop' LANGUAGE C;
DO $$ BEGIN PERFORM pgzx_event_reset(); END $$;
CREATE TABLE pgzx_event_inactive(v integer);
DO $$ BEGIN
  IF pgzx_event_count(0) <> 0 OR pgzx_event_count(1) <> 0 THEN RAISE EXCEPTION 'function declaration activated a binding'; END IF;
END $$;
CREATE EVENT TRIGGER pgzx_event_start_a ON ddl_command_start WHEN TAG IN ('CREATE TABLE') EXECUTE FUNCTION pgzx_event_start();
CREATE EVENT TRIGGER pgzx_event_start_b ON ddl_command_start WHEN TAG IN ('CREATE TABLE') EXECUTE FUNCTION pgzx_event_start();
CREATE EVENT TRIGGER pgzx_event_end ON ddl_command_end EXECUTE FUNCTION pgzx_event_observe();
CREATE TABLE pgzx_event_outer(v integer);
CREATE VIEW pgzx_event_nonmatching AS SELECT 1 AS v;
DO $$ BEGIN
  IF pgzx_event_count(0) <> 4 OR pgzx_event_count(1) <> 3 OR pgzx_event_count(4) <> 1
    OR to_regclass('pgzx_event_inner') IS NULL
  THEN RAISE EXCEPTION 'matching/nonmatching filters, multiple bindings or nested commands failed: %,%,%',pgzx_event_count(0),pgzx_event_count(1),pgzx_event_count(4); END IF;
END $$;
GRANT SELECT ON pgzx_event_outer TO PUBLIC;
CREATE SCHEMA pgzx_event_multi CREATE TABLE one(v integer) CREATE TABLE two(v integer);
DO $$ BEGIN
  IF pgzx_event_count(2) <> 1 OR pgzx_event_count(3) <> 2 THEN RAISE EXCEPTION 'nullable GRANT address or multi-object commands failed'; END IF;
END $$;
CREATE TABLE pgzx_event_drop_a(v integer);
CREATE TABLE pgzx_event_drop_b(v integer);
CREATE VIEW pgzx_event_view AS SELECT v FROM pgzx_event_drop_a;
CREATE TEMP TABLE pgzx_event_temp(v integer);
CREATE EVENT TRIGGER pgzx_event_drop ON sql_drop EXECUTE FUNCTION pgzx_event_observe();
DROP TABLE pgzx_event_drop_a,pgzx_event_drop_b CASCADE;
DROP TABLE pgzx_event_temp;
DO $$ BEGIN
  IF pgzx_event_count(5) <> 2 OR pgzx_event_count(6) <> 1 OR pgzx_event_count(7) <> 1 OR pgzx_event_count(8) <> 2
  THEN RAISE EXCEPTION 'DROP CASCADE, temporary or address metadata failed: %,%,%,%',pgzx_event_count(5),pgzx_event_count(6),pgzx_event_count(7),pgzx_event_count(8); END IF;
END $$;
CREATE TABLE pgzx_event_rewrite(v integer);
INSERT INTO pgzx_event_rewrite VALUES(7),(11);
CREATE EVENT TRIGGER pgzx_event_rewrite ON table_rewrite EXECUTE FUNCTION pgzx_event_observe();
ALTER TABLE pgzx_event_rewrite ALTER COLUMN v SET STATISTICS 100;
DO $$ BEGIN IF pgzx_event_count(9) <> 0 THEN RAISE EXCEPTION 'no-rewrite control rewrote the table'; END IF; END $$;
ALTER TABLE pgzx_event_rewrite ALTER COLUMN v TYPE bigint USING v::bigint;
DO $$ BEGIN
  IF pgzx_event_count(9) <> 1 OR (SELECT array_agg(v ORDER BY v) FROM pgzx_event_rewrite) IS DISTINCT FROM ARRAY[7,11]::bigint[]
  THEN RAISE EXCEPTION 'real rewrite receipt or converted data failed'; END IF;
END $$;
-- Signature and wrong-context errors are distinct, before callback entry.
DO $$
DECLARE q text;
BEGIN
  BEGIN PERFORM pgzx_event_start(); RAISE EXCEPTION 'ordinary event function call accepted';
  EXCEPTION WHEN SQLSTATE '0A000' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlEventTriggerContext' THEN RAISE; END IF; END;
  FOREACH q IN ARRAY ARRAY['SELECT pgzx_event_wrong_result()','SELECT pgzx_event_wrong_arg(1)','SELECT pgzx_event_wrong_set()'] LOOP
    BEGIN EXECUTE q; RAISE EXCEPTION 'wrong event signature accepted';
    EXCEPTION WHEN SQLSTATE '42804' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF; END;
  END LOOP;
END $$;
CREATE EVENT TRIGGER pgzx_event_phase ON ddl_command_start WHEN TAG IN ('CREATE TABLE') EXECUTE FUNCTION pgzx_event_phase();
DO $$
DECLARE mode integer;
BEGIN
  FOR mode IN 0..2 LOOP
    PERFORM pgzx_event_failure(mode);
    BEGIN CREATE TABLE pgzx_event_bad_phase(v integer); RAISE EXCEPTION 'wrong metadata phase accepted';
    EXCEPTION WHEN SQLSTATE '39P03' THEN IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlEventTriggerPhase' THEN RAISE; END IF; END;
    IF pgzx_event_cleaned() IS NOT TRUE OR to_regclass('pgzx_event_bad_phase') IS NOT NULL
      THEN RAISE EXCEPTION 'phase failure skipped cleanup or rollback'; END IF;
  END LOOP;
END $$;
DROP EVENT TRIGGER pgzx_event_phase;
CREATE EVENT TRIGGER pgzx_event_fault ON ddl_command_end WHEN TAG IN ('CREATE TABLE') EXECUTE FUNCTION pgzx_event_fail();
DO $$
DECLARE mode integer; expected text; message text;
BEGIN
  FOR mode IN 0..4 LOOP
    PERFORM pgzx_event_failure(mode);
    expected := CASE WHEN mode=0 THEN 'XX000' ELSE '22012' END;
    message := CASE WHEN mode=0 THEN 'Unexpected error: EventCallbackFailed' ELSE 'division by zero' END;
    BEGIN
      CREATE TABLE pgzx_event_failed(v integer);
      RAISE EXCEPTION 'callback/pending SPI error succeeded';
    EXCEPTION WHEN OTHERS THEN IF SQLSTATE IS DISTINCT FROM expected OR SQLERRM IS DISTINCT FROM message THEN RAISE; END IF; END;
    IF pgzx_event_cleaned() IS NOT TRUE OR pgzx_event_continued() IS NOT FALSE OR to_regclass('pgzx_event_failed') IS NOT NULL
      THEN RAISE EXCEPTION 'event callback cleanup, generation guard or DDL rollback failed in mode %',mode; END IF;
    IF (SELECT 21+21) <> 42 THEN RAISE EXCEPTION 'backend did not recover'; END IF;
  END LOOP;
END $$;
DROP EVENT TRIGGER pgzx_event_fault;
CREATE TABLE pgzx_event_recovered(v integer);
DO $$ BEGIN IF to_regclass('pgzx_event_recovered') IS NULL THEN RAISE EXCEPTION 'DDL did not recover after event errors'; END IF; END $$;
ROLLBACK;
DO $$ BEGIN
  IF EXISTS (SELECT FROM pg_event_trigger WHERE evtname LIKE 'pgzx_event_%') OR to_regclass('pgzx_event_outer') IS NOT NULL
    THEN RAISE EXCEPTION 'event declarations escaped rollback'; END IF;
END $$;
\endif
-- Transition tables are callback-local; all fixtures are temporary and rollback-only.
BEGIN;
SET LOCAL client_min_messages = warning;
CREATE TEMP TABLE tt_data(id int PRIMARY KEY, n int);
CREATE TEMP TABLE tt_log(op text, old_sum bigint, new_sum bigint);
CREATE FUNCTION pg_temp.tt_update() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_tt_update' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_insert() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_tt_insert' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_delete() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_tt_delete' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_nested() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_tt_nested' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_fault() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_tt_fault' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_failure(integer) RETURNS void AS '$libdir/pgzx_unit','pgzx_tt_failure' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_cleaned() RETURNS boolean AS '$libdir/pgzx_unit','pgzx_tt_cleaned' LANGUAGE C;
CREATE FUNCTION pg_temp.tt_resumed() RETURNS boolean AS '$libdir/pgzx_unit','pgzx_tt_resumed' LANGUAGE C;
CREATE TRIGGER u AFTER UPDATE ON tt_data REFERENCING OLD TABLE AS prev NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_update();
INSERT INTO tt_data VALUES (1,10),(2,20);
UPDATE tt_data SET n=n+1;
DO $$ BEGIN
 IF (SELECT count(*)=1 AND bool_and((old_sum,new_sum) IS NOT DISTINCT FROM (30::bigint,32::bigint)) FROM tt_log) IS DISTINCT FROM true THEN RAISE EXCEPTION 'transition update receipt'; END IF;
END $$;
CREATE TRIGGER i AFTER INSERT ON tt_data REFERENCING NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_insert();
CREATE TRIGGER d AFTER DELETE ON tt_data REFERENCING OLD TABLE AS prev FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_delete();
TRUNCATE tt_log;
INSERT INTO tt_data VALUES(3,30),(4,NULL);
DELETE FROM tt_data WHERE id>=3;
UPDATE tt_data SET n=42 WHERE false;
DO $$ BEGIN
  IF EXISTS ((SELECT * FROM tt_log EXCEPT ALL VALUES ('INSERT',NULL::bigint,30::bigint),('DELETE',30::bigint,NULL::bigint),('UPDATE',NULL::bigint,NULL::bigint))
    UNION ALL (VALUES ('INSERT',NULL::bigint,30::bigint),('DELETE',30::bigint,NULL::bigint),('UPDATE',NULL::bigint,NULL::bigint) EXCEPT ALL SELECT * FROM tt_log))
    OR (SELECT array_agg(n ORDER BY id) FROM tt_data) IS DISTINCT FROM ARRAY[11,21]
    THEN RAISE EXCEPTION 'insert/delete/empty transition receipts'; END IF;
END $$;
TRUNCATE tt_log;
INSERT INTO tt_data VALUES(2,25),(3,30) ON CONFLICT(id) DO UPDATE SET n=EXCLUDED.n;
DO $$ BEGIN
  IF EXISTS ((SELECT * FROM tt_log EXCEPT ALL VALUES ('INSERT',NULL::bigint,30::bigint),('UPDATE',21::bigint,25::bigint))
    UNION ALL (VALUES ('INSERT',NULL::bigint,30::bigint),('UPDATE',21::bigint,25::bigint) EXCEPT ALL SELECT * FROM tt_log))
    OR (SELECT array_agg(n ORDER BY id) FROM tt_data) IS DISTINCT FROM ARRAY[11,25,30]
    THEN RAISE EXCEPTION 'ON CONFLICT per-action transition receipts'; END IF;
END $$;
TRUNCATE tt_log;
MERGE INTO tt_data USING (VALUES (1,15),(2,0),(4,40)) AS v(id,n) ON tt_data.id=v.id
  WHEN MATCHED AND v.n=0 THEN DELETE
  WHEN MATCHED THEN UPDATE SET n=v.n
  WHEN NOT MATCHED THEN INSERT VALUES(v.id,v.n);
DO $$ BEGIN
  IF EXISTS ((SELECT * FROM tt_log EXCEPT ALL VALUES ('INSERT',NULL::bigint,40::bigint),('UPDATE',11::bigint,15::bigint),('DELETE',25::bigint,NULL::bigint))
    UNION ALL (VALUES ('INSERT',NULL::bigint,40::bigint),('UPDATE',11::bigint,15::bigint),('DELETE',25::bigint,NULL::bigint) EXCEPT ALL SELECT * FROM tt_log))
    OR (SELECT array_agg(n ORDER BY id) FROM tt_data) IS DISTINCT FROM ARRAY[15,30,40]
    THEN RAISE EXCEPTION 'MERGE per-action transition receipts'; END IF;
END $$;
CREATE TEMP TABLE tt_outer(id int PRIMARY KEY,n int);
CREATE TEMP TABLE tt_inner(id int PRIMARY KEY,n int);
INSERT INTO tt_outer VALUES(1,10),(2,20);
INSERT INTO tt_inner VALUES(1,100),(2,200);
CREATE TRIGGER u AFTER UPDATE ON tt_outer REFERENCING OLD TABLE AS prev NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_nested();
CREATE TRIGGER u AFTER UPDATE ON tt_inner REFERENCING OLD TABLE AS prev NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_update();
TRUNCATE tt_log;
UPDATE tt_outer SET n=n+1;
DO $$ BEGIN
  IF EXISTS ((SELECT * FROM tt_log EXCEPT ALL VALUES ('OUTER',30::bigint,32::bigint),('UPDATE',300::bigint,2300::bigint))
    UNION ALL (VALUES ('OUTER',30::bigint,32::bigint),('UPDATE',300::bigint,2300::bigint) EXCEPT ALL SELECT * FROM tt_log))
    OR (SELECT array_agg(n ORDER BY id) FROM tt_outer) IS DISTINCT FROM ARRAY[11,21]
    OR (SELECT array_agg(n ORDER BY id) FROM tt_inner) IS DISTINCT FROM ARRAY[1100,1200]
    THEN RAISE EXCEPTION 'nested transition aliases or outer frame changed'; END IF;
END $$;
CREATE TEMP TABLE tt_partition(id int,n int) PARTITION BY RANGE(n);
CREATE TEMP TABLE tt_low PARTITION OF tt_partition FOR VALUES FROM (0) TO (100);
CREATE TEMP TABLE tt_high PARTITION OF tt_partition FOR VALUES FROM (100) TO (200);
INSERT INTO tt_partition VALUES(1,10),(2,20);
CREATE TRIGGER u AFTER UPDATE ON tt_partition REFERENCING OLD TABLE AS prev NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_update();
TRUNCATE tt_log;
UPDATE tt_partition SET n=n+100;
DO $$ BEGIN
  IF (SELECT count(*)=1 AND bool_and(op='UPDATE' AND (old_sum,new_sum) IS NOT DISTINCT FROM (30::bigint,230::bigint)) FROM tt_log) IS DISTINCT FROM true
    OR EXISTS (SELECT FROM tt_low) OR (SELECT array_agg(n ORDER BY id) FROM tt_high) IS DISTINCT FROM ARRAY[110,120]
    THEN RAISE EXCEPTION 'partition movement parent UPDATE transition receipt'; END IF;
END $$;
CREATE TEMP TABLE tt_fault(id int,n int);
CREATE TEMP TABLE tt_recovery(mode int);
CREATE TRIGGER i AFTER INSERT ON tt_fault REFERENCING NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_fault();
DO $$
DECLARE mode integer; expected text;
BEGIN
  FOR mode IN 0..7 LOOP
    PERFORM pg_temp.tt_failure(mode);
    expected := CASE WHEN mode=0 THEN '39P01' WHEN mode IN (1,2) THEN '42804' WHEN mode=3 THEN '22004' ELSE '22012' END;
    BEGIN
      IF mode=1 THEN INSERT INTO tt_fault SELECT 1,1 WHERE false;
      ELSE INSERT INTO tt_fault VALUES(1,NULL); END IF;
      RAISE EXCEPTION 'transition callback error absent in mode %',mode;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE IS DISTINCT FROM expected OR (mode>=4 AND SQLERRM IS DISTINCT FROM 'division by zero') THEN RAISE; END IF;
    END;
    IF pg_temp.tt_cleaned() IS DISTINCT FROM true OR pg_temp.tt_resumed() IS DISTINCT FROM false OR EXISTS (SELECT FROM tt_fault)
      THEN RAISE EXCEPTION 'transition cleanup, generation guard or rollback failed in mode %',mode; END IF;
    INSERT INTO tt_recovery VALUES(mode);
  END LOOP;
END $$;
DROP TRIGGER i ON tt_fault;
CREATE TRIGGER i AFTER INSERT ON tt_fault REFERENCING NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_insert();
TRUNCATE tt_log;
INSERT INTO tt_fault VALUES(1,42);
DO $$ BEGIN
  IF (SELECT count(*) FROM tt_recovery) IS DISTINCT FROM 8::bigint
    OR (SELECT count(*)=1 AND bool_and(op='INSERT' AND old_sum IS NULL AND new_sum=42) FROM tt_log) IS DISTINCT FROM true
    OR (SELECT n FROM tt_fault) IS DISTINCT FROM 42
    THEN RAISE EXCEPTION 'transition callback did not recover'; END IF;
END $$;
ROLLBACK;
DO $$ BEGIN
  IF to_regclass('pg_temp.tt_data') IS NOT NULL OR to_regclass('pg_temp.tt_log') IS NOT NULL OR to_regclass('pg_temp.tt_partition') IS NOT NULL
    OR to_regprocedure('pg_temp.tt_update()') IS NOT NULL THEN RAISE EXCEPTION 'transition fixtures escaped rollback'; END IF;
END $$;

-- Saved native statements outlive both their SPI frame and real transactions.
BEGIN;
CREATE TEMP TABLE saved_context AS SELECT pg_backend_pid() AS backend,current_setting('search_path') AS path;
CREATE TEMP TABLE saved_source(v integer);
INSERT INTO saved_source VALUES(41);
CREATE TEMP TABLE saved_result(v integer);
INSERT INTO saved_result VALUES(42);
CREATE TEMP TABLE pg_settings(name text,setting text);
INSERT INTO pg_temp.pg_settings VALUES('block_size','17');
CREATE TEMP SEQUENCE saved_attempts;
CREATE FUNCTION pg_temp.saved_fault(n integer) RETURNS integer LANGUAGE plpgsql AS $$
BEGIN
  PERFORM nextval('pg_temp.saved_attempts');
  RETURN 42 / n;
END $$;
CREATE FUNCTION pg_temp.saved_make() RETURNS void AS '$libdir/pgzx_unit','pgzx_saved_make' LANGUAGE C;
CREATE FUNCTION pg_temp.saved_read(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_saved_read' LANGUAGE C;
CREATE FUNCTION pg_temp.saved_result() RETURNS integer AS '$libdir/pgzx_unit','pgzx_saved_result' LANGUAGE C;
CREATE FUNCTION pg_temp.saved_search() RETURNS integer AS '$libdir/pgzx_unit','pgzx_saved_search' LANGUAGE C;
CREATE FUNCTION pg_temp.saved_fail(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_saved_fail' LANGUAGE C;
CREATE FUNCTION pg_temp.saved_cleaned() RETURNS boolean AS '$libdir/pgzx_unit','pgzx_saved_cleaned' LANGUAGE C;
CREATE FUNCTION pg_temp.saved_close() RETURNS void AS '$libdir/pgzx_unit','pgzx_saved_close' LANGUAGE C;
SET LOCAL search_path TO pg_catalog,pg_temp;
DO $$ BEGIN
  PERFORM pg_temp.saved_make();
  IF pg_temp.saved_read(1) IS DISTINCT FROM 42 OR pg_temp.saved_result() IS DISTINCT FROM 42
    OR pg_temp.saved_search() IS DISTINCT FROM current_setting('block_size')::integer
    THEN RAISE EXCEPTION 'saved initial execution'; END IF;
EXCEPTION WHEN OTHERS THEN
  PERFORM pg_temp.saved_close();
  RAISE;
END $$;
COMMIT;
BEGIN;
UPDATE pg_temp.saved_source SET v=99;
DO $$ BEGIN
  IF pg_temp.saved_read(1) IS DISTINCT FROM 100
    OR NOT EXISTS (SELECT FROM pg_temp.saved_context WHERE backend=pg_backend_pid() AND path=current_setting('search_path'))
    THEN RAISE EXCEPTION 'saved new transaction or backend/search_path changed'; END IF;
END $$;
ROLLBACK;
DO $$ BEGIN
  IF pg_temp.saved_read(1) IS DISTINCT FROM 42 THEN RAISE EXCEPTION 'saved rollback'; END IF;
END $$;
BEGIN;
ALTER TABLE pg_temp.saved_source ADD COLUMN unused text;
DO $$ BEGIN
  IF pg_temp.saved_read(2) IS DISTINCT FROM 43 THEN RAISE EXCEPTION 'saved compatible ALTER'; END IF;
END $$;
DROP TABLE pg_temp.saved_source;
DO $$
DECLARE attempt integer;
BEGIN
  FOR attempt IN 1..3 LOOP
    BEGIN PERFORM pg_temp.saved_read(1); RAISE EXCEPTION 'saved missing table accepted';
    EXCEPTION WHEN undefined_table THEN
      IF SQLERRM IS DISTINCT FROM 'relation "pg_temp.saved_source" does not exist' THEN RAISE; END IF;
    END;
    IF pg_temp.saved_cleaned() IS DISTINCT FROM true THEN RAISE EXCEPTION 'saved lookup skipped cleanup'; END IF;
  END LOOP;
END $$;
CREATE TEMP TABLE saved_source(v integer);
INSERT INTO pg_temp.saved_source VALUES(51);
DO $$ BEGIN
  IF pg_temp.saved_read(1) IS DISTINCT FROM 52 THEN RAISE EXCEPTION 'saved DROP/CREATE revalidation'; END IF;
END $$;
ALTER TABLE pg_temp.saved_result ALTER COLUMN v TYPE bigint;
DO $$
DECLARE attempt integer;
BEGIN
  FOR attempt IN 1..3 LOOP
    BEGIN PERFORM pg_temp.saved_result(); RAISE EXCEPTION 'saved incompatible result accepted';
    EXCEPTION WHEN datatype_mismatch THEN NULL;
    END;
    IF pg_temp.saved_cleaned() IS DISTINCT FROM true THEN RAISE EXCEPTION 'saved result skipped cleanup'; END IF;
  END LOOP;
END $$;
ALTER TABLE pg_temp.saved_result ALTER COLUMN v TYPE integer;
DO $$ BEGIN
  IF pg_temp.saved_result() IS DISTINCT FROM 42 THEN RAISE EXCEPTION 'saved result recovery'; END IF;
END $$;
SET LOCAL search_path TO pg_catalog,pg_temp;
DO $$ BEGIN
  IF pg_temp.saved_search() IS DISTINCT FROM current_setting('block_size')::integer THEN RAISE EXCEPTION 'saved catalog search_path'; END IF;
END $$;
SET LOCAL search_path TO pg_temp,pg_catalog;
DO $$ BEGIN
  IF pg_temp.saved_search() IS DISTINCT FROM 17 THEN RAISE EXCEPTION 'saved shadow search_path'; END IF;
END $$;
SET LOCAL search_path TO pg_catalog,pg_temp;
DO $$ BEGIN
  IF pg_temp.saved_search() IS DISTINCT FROM current_setting('block_size')::integer THEN RAISE EXCEPTION 'saved restored search_path'; END IF;
END $$;
DO $$
DECLARE attempt integer; portals bigint;
BEGIN
  SELECT count(*) INTO portals FROM pg_catalog.pg_cursors;
  FOR attempt IN 1..3 LOOP
    BEGIN PERFORM pg_temp.saved_fail(0); RAISE EXCEPTION 'saved division error swallowed';
    EXCEPTION WHEN division_by_zero THEN
      IF SQLERRM IS DISTINCT FROM 'division by zero' THEN RAISE; END IF;
    END;
    IF pg_temp.saved_cleaned() IS DISTINCT FROM true
      OR (SELECT last_value FROM pg_temp.saved_attempts) IS DISTINCT FROM attempt::bigint
      OR (SELECT count(*) FROM pg_catalog.pg_cursors) IS DISTINCT FROM portals
      OR pg_temp.saved_read(1) IS DISTINCT FROM 52 THEN RAISE EXCEPTION 'saved failure replay, cleanup or fresh-session recovery'; END IF;
  END LOOP;
  IF pg_temp.saved_fail(1) IS DISTINCT FROM 42
    OR (SELECT last_value FROM pg_temp.saved_attempts) IS DISTINCT FROM 4::bigint
    THEN RAISE EXCEPTION 'saved success replay or recovery'; END IF;
END $$;
ROLLBACK;
-- The same owner survives a transaction containing DDL and caught native errors.
DO $$ BEGIN
  IF pg_temp.saved_read(1) IS DISTINCT FROM 42 OR pg_temp.saved_result() IS DISTINCT FROM 42
    OR pg_temp.saved_fail(1) IS DISTINCT FROM 42
    OR (SELECT last_value FROM pg_temp.saved_attempts) IS DISTINCT FROM 5::bigint
    OR NOT EXISTS (SELECT FROM pg_temp.saved_context WHERE backend=pg_backend_pid() AND path=current_setting('search_path'))
    THEN RAISE EXCEPTION 'saved execution or backend/search_path after DDL/error rollback'; END IF;
  PERFORM pg_temp.saved_close();
  PERFORM pg_temp.saved_close();
EXCEPTION WHEN OTHERS THEN
  PERFORM pg_temp.saved_close();
  RAISE;
END $$;
DROP FUNCTION pg_temp.saved_make(),pg_temp.saved_read(integer),pg_temp.saved_result(),pg_temp.saved_search(),
  pg_temp.saved_fail(integer),pg_temp.saved_cleaned(),pg_temp.saved_close(),pg_temp.saved_fault(integer);
DROP TABLE pg_temp.saved_source,pg_temp.saved_result,pg_temp.pg_settings,pg_temp.saved_context;
DROP SEQUENCE pg_temp.saved_attempts;
DO $$ BEGIN
  IF to_regclass('pg_temp.saved_source') IS NOT NULL OR to_regclass('pg_temp.saved_result') IS NOT NULL
    OR to_regclass('pg_temp.pg_settings') IS NOT NULL OR to_regclass('pg_temp.saved_attempts') IS NOT NULL
    OR to_regclass('pg_temp.saved_context') IS NOT NULL
    OR to_regprocedure('pg_temp.saved_make()') IS NOT NULL OR to_regprocedure('pg_temp.saved_read(integer)') IS NOT NULL
    OR to_regprocedure('pg_temp.saved_result()') IS NOT NULL OR to_regprocedure('pg_temp.saved_search()') IS NOT NULL
    OR to_regprocedure('pg_temp.saved_fail(integer)') IS NOT NULL OR to_regprocedure('pg_temp.saved_cleaned()') IS NOT NULL
    OR to_regprocedure('pg_temp.saved_close()') IS NOT NULL OR to_regprocedure('pg_temp.saved_fault(integer)') IS NOT NULL
    THEN RAISE EXCEPTION 'saved temporary fixtures escaped cleanup'; END IF;
END $$;
-- Scroll plans, not portals, survive real transactions and native revalidation.
BEGIN;
CREATE TEMP TABLE scroll_source(n integer);
INSERT INTO scroll_source VALUES(1),(2),(3),(4);
CREATE TEMP TABLE scroll_writes(n integer);
CREATE TEMP SEQUENCE scroll_attempts;
CREATE FUNCTION pg_temp.scroll_fault(n integer) RETURNS integer LANGUAGE plpgsql VOLATILE AS $$
BEGIN
  PERFORM nextval('pg_temp.scroll_attempts');
  IF n=3 THEN RETURN 1/(n-3); END IF;
  RETURN n;
END $$;
CREATE FUNCTION pg_temp.scroll_make() RETURNS void AS '$libdir/pgzx_unit','pgzx_scroll_make' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_read() RETURNS integer AS '$libdir/pgzx_unit','pgzx_scroll_read' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_close() RETURNS void AS '$libdir/pgzx_unit','pgzx_scroll_close' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_lock() RETURNS void AS '$libdir/pgzx_unit','pgzx_scroll_lock' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_write(boolean,boolean,integer) RETURNS void AS '$libdir/pgzx_unit','pgzx_scroll_write' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_fail(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_scroll_fail' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_progress() RETURNS integer AS '$libdir/pgzx_unit','pgzx_scroll_progress' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_cleaned() RETURNS boolean AS '$libdir/pgzx_unit','pgzx_scroll_cleaned' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_transition() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_scroll_transition' LANGUAGE C;
CREATE FUNCTION pg_temp.scroll_transition_result() RETURNS integer AS '$libdir/pgzx_unit','pgzx_scroll_transition_result' LANGUAGE C;
DO $$ BEGIN PERFORM pg_temp.scroll_make(); END $$;
COMMIT;
BEGIN;
DO $$ BEGIN
  IF pg_temp.scroll_read() IS DISTINCT FROM 32 OR pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'wrong scroll result'; END IF;
END $$;
UPDATE pg_temp.scroll_source SET n=n*10;
DO $$ BEGIN
  IF pg_temp.scroll_read() IS DISTINCT FROM 320 THEN RAISE EXCEPTION 'scroll transaction snapshot'; END IF;
END $$;
ROLLBACK;
DO $$ BEGIN
  IF pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'scroll rollback or fresh position'; END IF;
END $$;
BEGIN;
ALTER TABLE pg_temp.scroll_source ADD COLUMN unused text;
DO $$ BEGIN
  IF pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'scroll compatible ALTER revalidation'; END IF;
END $$;
DROP TABLE pg_temp.scroll_source;
CREATE TEMP TABLE scroll_source(n integer);
INSERT INTO pg_temp.scroll_source VALUES(5),(6),(7),(8);
DO $$ BEGIN
  IF pg_temp.scroll_read() IS DISTINCT FROM 76 THEN RAISE EXCEPTION 'scroll DROP/CREATE revalidation'; END IF;
END $$;
ROLLBACK;
DO $$ BEGIN
  IF pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'scroll DDL rollback revalidation'; END IF;
END $$;
BEGIN;
CREATE TEMP TABLE scroll_changes(n integer);
CREATE TRIGGER scroll_changed AFTER INSERT ON scroll_changes REFERENCING NEW TABLE AS changed FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.scroll_transition();
INSERT INTO scroll_changes VALUES(4),(1),(3),(2);
DO $$ BEGIN
  IF pg_temp.scroll_transition_result() IS DISTINCT FROM 32 OR pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'scroll transition navigation or saved owner damaged'; END IF;
END $$;
ROLLBACK;
DO $$
DECLARE portals bigint; retained boolean; operation integer; expected integer[];
BEGIN
  SELECT count(*) INTO portals FROM pg_catalog.pg_cursors;
  BEGIN
    PERFORM pg_temp.scroll_lock();
    RAISE EXCEPTION 'SCROLL with row lock accepted';
  EXCEPTION WHEN SQLSTATE '0A000' THEN
    IF SQLERRM IS DISTINCT FROM 'DECLARE SCROLL CURSOR ... FOR UPDATE/SHARE is not supported' THEN RAISE; END IF;
  END;
  IF pg_temp.scroll_cleaned() IS DISTINCT FROM true OR pg_temp.scroll_progress() IS DISTINCT FROM 1
    OR (SELECT count(*) FROM pg_catalog.pg_cursors) IS DISTINCT FROM portals
    OR pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'scroll lock cleanup or recovery'; END IF;
  FOREACH retained IN ARRAY ARRAY[false,true] LOOP
    FOR operation IN 0..2 LOOP
      IF operation>0 THEN INSERT INTO pg_temp.scroll_writes VALUES(42); END IF;
      expected := CASE WHEN operation=0 THEN NULL::integer[] ELSE ARRAY[42] END;
      BEGIN
        PERFORM pg_temp.scroll_write(retained,true,operation);
        RAISE EXCEPTION 'read-only scroll DML RETURNING accepted';
      EXCEPTION WHEN SQLSTATE '0A000' THEN
        IF SQLERRM IS DISTINCT FROM (ARRAY['INSERT','UPDATE','DELETE'])[operation+1] || ' is not allowed in a non-volatile function' THEN RAISE; END IF;
      END;
      IF pg_temp.scroll_cleaned() IS DISTINCT FROM true OR pg_temp.scroll_progress() IS DISTINCT FROM 1
        OR (SELECT array_agg(n) FROM pg_temp.scroll_writes) IS DISTINCT FROM expected
        OR (SELECT count(*) FROM pg_catalog.pg_cursors) IS DISTINCT FROM portals THEN RAISE EXCEPTION 'scroll read_only ignored, late failure or leaked portal'; END IF;
      PERFORM pg_temp.scroll_write(retained,false,operation);
      IF pg_temp.scroll_cleaned() IS DISTINCT FROM true OR pg_temp.scroll_progress() IS DISTINCT FROM 2
        OR (SELECT array_agg(n) FROM pg_temp.scroll_writes) IS DISTINCT FROM expected
        OR (SELECT count(*) FROM pg_catalog.pg_cursors) IS DISTINCT FROM portals THEN RAISE EXCEPTION 'scroll DML RETURNING was not rejected before write or leaked portal'; END IF;
      DELETE FROM pg_temp.scroll_writes;
    END LOOP;
  END LOOP;
END $$;
-- Volatile predicate runs on navigation, including MOVE, rather than at open.
DO $$
DECLARE moving boolean; attempt integer; calls bigint := 0; portals bigint;
BEGIN
  SELECT count(*) INTO portals FROM pg_catalog.pg_cursors;
  FOREACH moving IN ARRAY ARRAY[false,true] LOOP
    FOR attempt IN 1..3 LOOP
      BEGIN
        PERFORM pg_temp.scroll_fail(moving);
        RAISE EXCEPTION 'scroll navigation error swallowed';
      EXCEPTION WHEN SQLSTATE '22012' THEN
        IF SQLERRM IS DISTINCT FROM 'division by zero' THEN RAISE; END IF;
      END;
      calls := calls+3;
      IF pg_temp.scroll_cleaned() IS DISTINCT FROM true OR pg_temp.scroll_progress() IS DISTINCT FROM 3
        OR (SELECT last_value FROM pg_temp.scroll_attempts) IS DISTINCT FROM calls
        OR (SELECT count(*) FROM pg_catalog.pg_cursors) IS DISTINCT FROM portals
        OR pg_temp.scroll_read() IS DISTINCT FROM 32 THEN RAISE EXCEPTION 'scroll navigation progress, replay, cleanup or recovery'; END IF;
    END LOOP;
  END LOOP;
END $$;
DO $$ BEGIN
  PERFORM pg_temp.scroll_close();
  PERFORM pg_temp.scroll_close();
  IF EXISTS (SELECT FROM pg_catalog.pg_backend_memory_contexts WHERE name='CachedPlanSource'
      AND ident='SELECT n FROM pg_temp.scroll_source ORDER BY n')
    OR EXISTS (SELECT FROM pg_catalog.pg_cursors WHERE statement='SELECT n FROM pg_temp.scroll_source ORDER BY n')
    THEN RAISE EXCEPTION 'scroll saved plan or portal escaped explicit close'; END IF;
END $$;
DROP FUNCTION pg_temp.scroll_make(),pg_temp.scroll_read(),pg_temp.scroll_close(),pg_temp.scroll_lock(),
  pg_temp.scroll_write(boolean,boolean,integer),pg_temp.scroll_fail(boolean),pg_temp.scroll_progress(),pg_temp.scroll_cleaned(),
  pg_temp.scroll_transition(),pg_temp.scroll_transition_result(),pg_temp.scroll_fault(integer);
DROP TABLE pg_temp.scroll_source,pg_temp.scroll_writes;
DROP SEQUENCE pg_temp.scroll_attempts;
DO $$ BEGIN
  IF to_regclass('pg_temp.scroll_source') IS NOT NULL OR to_regclass('pg_temp.scroll_writes') IS NOT NULL
    OR to_regclass('pg_temp.scroll_changes') IS NOT NULL OR to_regclass('pg_temp.scroll_attempts') IS NOT NULL
    OR EXISTS (SELECT FROM pg_catalog.pg_proc WHERE pronamespace=pg_my_temp_schema() AND proname LIKE 'scroll_%')
    THEN RAISE EXCEPTION 'scroll temporary fixtures escaped cleanup'; END IF;
END $$;
-- WITH HOLD: each call uses a new SPI frame in this backend.
CREATE FUNCTION pg_temp.hold_open(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_open' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_next(boolean) RETURNS integer AS '$libdir/pgzx_unit','pgzx_hold_next' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_close(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_close' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_move(integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_hold_move' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_probe(text) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_probe' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_stale(scrolling boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    PERFORM pg_temp.hold_next(scrolling);
    RAISE EXCEPTION 'stale hold cursor fetched';
  EXCEPTION WHEN SQLSTATE 'XX000' THEN
    IF SQLERRM IS DISTINCT FROM 'Unexpected error: SPIClosed' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.hold_close(scrolling);
END $$;
CREATE TEMP TABLE hold_data(n integer);
INSERT INTO hold_data VALUES (4),(1),(3),(2);
CREATE TEMP VIEW hold_source AS SELECT n FROM hold_data ORDER BY n;
BEGIN;
DO $$ BEGIN
  PERFORM pg_temp.hold_open(false);
  IF pg_temp.hold_next(false) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'first forward row'; END IF;
END $$;
SAVEPOINT creating;
DO $$ BEGIN
  PERFORM pg_temp.hold_open(true);
  IF pg_temp.hold_next(true) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'first scroll row'; END IF;
  IF (SELECT array_agg(is_scrollable ORDER BY is_scrollable) FROM pg_cursors WHERE is_holdable)
      IS DISTINCT FROM ARRAY[false,true] THEN RAISE EXCEPTION 'hold flags'; END IF;
END $$;
RELEASE SAVEPOINT creating;
COMMIT;
UPDATE hold_data SET n=n+10;
DROP VIEW hold_source;
DROP TABLE hold_data;
BEGIN;
SAVEPOINT reading;
DO $$ BEGIN
  IF pg_temp.hold_next(false) IS DISTINCT FROM 2 OR pg_temp.hold_next(true) IS DISTINCT FROM 2
    THEN RAISE EXCEPTION 'hold position after commit and source changes'; END IF;
END $$;
ROLLBACK TO reading;
DO $$ BEGIN
  IF pg_temp.hold_next(true) IS DISTINCT FROM 3 THEN RAISE EXCEPTION 'savepoint rewound scroll'; END IF;
END $$;
ROLLBACK;
DO $$ DECLARE portal text; n integer; BEGIN
  IF pg_temp.hold_next(false) IS DISTINCT FROM 3 OR pg_temp.hold_next(true) IS DISTINCT FROM 4
    THEN RAISE EXCEPTION 'rollback rewound held rows'; END IF;
  SELECT name INTO STRICT portal FROM pg_cursors WHERE is_holdable AND is_scrollable;
  EXECUTE format('MOVE ABSOLUTE 1 FROM %I',portal);
  IF pg_temp.hold_next(true) IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'external MOVE ignored'; END IF;
  IF pg_temp.hold_move(-1) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'negative absolute MOVE'; END IF;
  EXECUTE format('FETCH RELATIVE 0 FROM %I',portal) INTO STRICT n;
  IF n IS DISTINCT FROM 4 OR pg_temp.hold_next(true) IS NOT NULL THEN RAISE EXCEPTION 'held current row or EOF'; END IF;
  PERFORM pg_temp.hold_close(true);
  IF pg_temp.hold_next(false) IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'forward owner damaged'; END IF;
  IF pg_temp.hold_next(false) IS NOT NULL THEN RAISE EXCEPTION 'forward EOF'; END IF;
  PERFORM pg_temp.hold_close(false);
  IF EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'held portal leaked'; END IF;
END $$;
CREATE TEMP TABLE hold_source(n integer);
INSERT INTO hold_source VALUES (42);
BEGIN;
DO $$ BEGIN PERFORM pg_temp.hold_open(false); END $$;
ROLLBACK;
DO $$ BEGIN PERFORM pg_temp.hold_stale(false); END $$;
BEGIN;
SAVEPOINT creating;
DO $$ BEGIN PERFORM pg_temp.hold_open(true); END $$;
ROLLBACK TO creating;
DO $$ BEGIN PERFORM pg_temp.hold_stale(true); END $$;
COMMIT;
-- Compare actual DECLARE errors, not a generic callback failure.
CREATE TEMP SEQUENCE hold_calls;
DO $$ DECLARE q text; code text; msg text; BEGIN
  FOREACH q IN ARRAY ARRAY['SELECT * FROM hold_source FOR UPDATE','SELECT * FROM hold_source FOR SHARE',
    'WITH w AS (INSERT INTO hold_source VALUES(99) RETURNING n) SELECT * FROM w',
    'INSERT INTO hold_source VALUES(99) RETURNING n'] LOOP
    BEGIN
      EXECUTE 'DECLARE native NO SCROLL CURSOR WITH HOLD FOR '||q;
      RAISE EXCEPTION 'native accepted %',q;
    EXCEPTION WHEN SQLSTATE '0A000' OR SQLSTATE '42601' THEN code := SQLSTATE; msg := SQLERRM; END;
    BEGIN
      PERFORM pg_temp.hold_probe(q);
      RAISE EXCEPTION 'hold accepted %',q;
    EXCEPTION WHEN SQLSTATE '0A000' OR SQLSTATE '42601' THEN
      IF SQLSTATE IS DISTINCT FROM code OR SQLERRM IS DISTINCT FROM msg THEN RAISE; END IF;
    END;
  END LOOP;
  BEGIN
    PERFORM pg_temp.hold_probe('SELECT 1; SELECT nextval(''pg_temp.hold_calls'')');
    RAISE EXCEPTION 'accepted trailing statement';
  EXCEPTION WHEN SQLSTATE 'XX000' THEN
    IF SQLERRM IS DISTINCT FROM 'Unexpected error: SPINotCursor' THEN RAISE; END IF;
  END;
  IF (SELECT is_called FROM hold_calls) OR EXISTS (SELECT FROM pg_cursors WHERE is_holdable)
    THEN RAISE EXCEPTION 'trailing statement executed or failed open leaked'; END IF;
END $$;
DROP TABLE hold_source;
-- A fetch fails on row two. Sequence increments survive exception rollback.
CREATE TEMP VIEW hold_source AS SELECT 1/(2-nextval('hold_calls')::integer) AS n FROM generate_series(1,3);
DO $$ BEGIN
  PERFORM pg_temp.hold_open(false);
  IF pg_temp.hold_next(false) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'early evaluation'; END IF;
  BEGIN
    PERFORM pg_temp.hold_next(false);
    RAISE EXCEPTION 'fetch failure swallowed';
  EXCEPTION WHEN SQLSTATE '22012' THEN NULL;
  END;
  PERFORM pg_temp.hold_stale(false);
  IF (SELECT last_value FROM hold_calls) <> 2 OR EXISTS (SELECT FROM pg_cursors WHERE is_holdable)
    THEN RAISE EXCEPTION 'failed fetch replayed or leaked'; END IF;
END $$;
-- Compare partial reads and commit-time evaluation with independent native cursors.
ALTER SEQUENCE hold_calls RESTART;
CREATE TEMP SEQUENCE native_calls;
CREATE OR REPLACE TEMP VIEW hold_source AS SELECT nextval('hold_calls')::integer AS n FROM generate_series(1,4);
CREATE FUNCTION pg_temp.hold_partial(scrolling boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c refcursor := 'native'; n integer;
BEGIN
  PERFORM pg_temp.hold_open(scrolling);
  FOR i IN 1..2 LOOP
    FETCH NEXT FROM c INTO n;
    IF n IS DISTINCT FROM i OR pg_temp.hold_next(scrolling) IS DISTINCT FROM n THEN RAISE EXCEPTION 'partial volatile read'; END IF;
  END LOOP;
  IF (SELECT last_value FROM hold_calls) <> 2 THEN RAISE EXCEPTION 'eager materialization'; END IF;
END $$;
BEGIN;
DECLARE native NO SCROLL CURSOR WITH HOLD FOR SELECT nextval('native_calls') FROM generate_series(1,4);
DO $$ BEGIN PERFORM pg_temp.hold_partial(false); END $$;
COMMIT;
DO $$ DECLARE c refcursor := 'native'; n integer; BEGIN
  IF (SELECT last_value FROM native_calls) <> 4 OR (SELECT last_value FROM hold_calls) <> 4
    THEN RAISE EXCEPTION 'NO SCROLL commit evaluation'; END IF;
  FETCH NEXT FROM c INTO n;
  IF n IS DISTINCT FROM 3 OR pg_temp.hold_next(false) IS DISTINCT FROM n THEN RAISE EXCEPTION 'NO SCROLL position'; END IF;
  PERFORM pg_temp.hold_close(false);
END $$;
CLOSE native;
ALTER SEQUENCE hold_calls RESTART;
ALTER SEQUENCE native_calls RESTART;
BEGIN;
DECLARE native SCROLL CURSOR WITH HOLD FOR SELECT nextval('native_calls') FROM generate_series(1,4);
DO $$ BEGIN PERFORM pg_temp.hold_partial(true); END $$;
COMMIT;
DO $$ DECLARE c refcursor := 'native'; n integer; BEGIN
  IF (SELECT last_value FROM native_calls) <> 6 OR (SELECT last_value FROM hold_calls) <> 6
    THEN RAISE EXCEPTION 'SCROLL commit evaluation'; END IF;
  FETCH NEXT FROM c INTO n;
  IF n IS DISTINCT FROM 5 OR pg_temp.hold_next(true) IS DISTINCT FROM n THEN RAISE EXCEPTION 'SCROLL position after rewind'; END IF;
  FETCH PRIOR FROM c INTO n;
  PERFORM pg_temp.hold_move(1);
  IF n IS DISTINCT FROM 4 OR pg_temp.hold_next(true) IS DISTINCT FROM n THEN RAISE EXCEPTION 'SCROLL volatile materialization'; END IF;
END $$;
CLOSE native;
-- Replace the persisted cursor, not merely a portal in its creating frame.
DO $$ DECLARE portal text; n integer; BEGIN
  SELECT name INTO STRICT portal FROM pg_cursors WHERE is_holdable;
  EXECUTE format('CLOSE %I',portal);
  EXECUTE format('DECLARE %I SCROLL CURSOR WITH HOLD FOR SELECT 99',portal);
  PERFORM pg_temp.hold_stale(true);
  EXECUTE format('FETCH NEXT FROM %I',portal) INTO STRICT n;
  IF n IS DISTINCT FROM 99 THEN RAISE EXCEPTION 'stale owner touched replacement'; END IF;
  EXECUTE format('CLOSE %I',portal);
END $$;
-- Row three fails during persistence, not during DECLARE or the first fetch.
ALTER SEQUENCE native_calls RESTART;
ALTER SEQUENCE hold_calls RESTART;
CREATE OR REPLACE TEMP VIEW hold_source AS SELECT 1/(3-nextval('hold_calls')::integer) AS n FROM generate_series(1,4);
\set VERBOSITY sqlstate
BEGIN;
DECLARE native NO SCROLL CURSOR WITH HOLD FOR SELECT 1/(3-nextval('native_calls')::integer) FROM generate_series(1,4);
DO $$ DECLARE c refcursor := 'native'; n integer; BEGIN
  FETCH NEXT FROM c INTO n;
  IF n IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'native first row'; END IF;
END $$;
COMMIT;
\set native_state :SQLSTATE
BEGIN;
DO $$ BEGIN
  PERFORM pg_temp.hold_open(false);
  IF pg_temp.hold_next(false) IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'managed first row'; END IF;
END $$;
COMMIT;
\set VERBOSITY default
SELECT 1 / (:'native_state' = '22012' AND :'SQLSTATE' = :'native_state')::int AS commit_states_match \gset
DO $$ BEGIN
  PERFORM pg_temp.hold_stale(false);
  IF (SELECT last_value FROM native_calls) <> 3 OR (SELECT last_value FROM hold_calls) <> 3
    OR EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'commit failure replay or leak'; END IF;
END $$;
-- Recovery: the executor calls back into its own cursor only at COMMIT.
CREATE FUNCTION pg_temp.hold_active(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_hold_active' LANGUAGE C;
CREATE OR REPLACE TEMP VIEW hold_source AS SELECT pg_temp.hold_active(i) AS n FROM generate_series(1,2) i;
BEGIN;
DO $$ BEGIN PERFORM pg_temp.hold_open(true); END $$;
COMMIT;
DO $$ BEGIN
  IF pg_temp.hold_next(true) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'materialization reentry'; END IF;
  PERFORM pg_temp.hold_close(true);
END $$;
-- The bound text and SQL NULL must survive the source frame, commit and table drop.
CREATE FUNCTION pg_temp.hold_bind(text) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_bind' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_read_bound() RETURNS text AS '$libdir/pgzx_unit','pgzx_hold_read_bound' LANGUAGE C;
CREATE TEMP TABLE hold_toast(t text);
ALTER TABLE hold_toast ALTER COLUMN t SET STORAGE EXTERNAL;
INSERT INTO hold_toast VALUES (repeat('abcd',16384));
BEGIN;
DO $$ BEGIN PERFORM pg_temp.hold_bind(t) FROM hold_toast; END $$;
COMMIT;
DROP TABLE hold_toast;
DO $$ BEGIN
  IF pg_temp.hold_read_bound() IS DISTINCT FROM repeat('abcd',16384) THEN RAISE EXCEPTION 'lost bound text'; END IF;
  PERFORM pg_temp.hold_close(false);
END $$;
-- Each held result exceeds work_mem. Inspect only this backend's files on opt-in servers.
CREATE OR REPLACE TEMP VIEW hold_source AS SELECT generate_series(1,50000) AS n;
BEGIN;
SET LOCAL work_mem='64kB';
DECLARE native SCROLL CURSOR WITH HOLD FOR SELECT n FROM hold_source;
MOVE FORWARD 2 FROM native;
DO $$ BEGIN PERFORM pg_temp.hold_open(true); PERFORM pg_temp.hold_move(2); END $$;
COMMIT;
\if :pgzx_disposable
CREATE TEMP VIEW hold_files AS SELECT * FROM pg_ls_tmpdir() WHERE starts_with(name,'pgsql_tmp'||pg_backend_pid()||'.') AND size > 65536;
DO $$ BEGIN IF (SELECT count(*) FROM hold_files) <> 2 THEN RAISE EXCEPTION 'expected two spilled portals'; END IF; END $$;
\endif
DO $$ DECLARE c refcursor := 'native'; n integer; BEGIN
  FETCH NEXT FROM c INTO n;
  IF n IS DISTINCT FROM 3 OR pg_temp.hold_next(true) IS DISTINCT FROM n THEN RAISE EXCEPTION 'spill position'; END IF;
  FETCH LAST FROM c INTO n;
  PERFORM pg_temp.hold_move(-2);
  IF n IS DISTINCT FROM 50000 OR pg_temp.hold_next(true) IS DISTINCT FROM n THEN RAISE EXCEPTION 'spill end'; END IF;
END $$;
CLOSE native;
\if :pgzx_disposable
DO $$ BEGIN IF (SELECT count(*) FROM hold_files) <> 1 THEN RAISE EXCEPTION 'expected managed spill'; END IF; END $$;
\endif
DO $$ BEGIN PERFORM pg_temp.hold_close(true); END $$;
\if :pgzx_disposable
DO $$ BEGIN IF EXISTS (SELECT FROM hold_files) THEN RAISE EXCEPTION 'spill leaked'; END IF; END $$;
\endif
\if :pgzx_disposable
-- Materialized view population runs under SECURITY_RESTRICTED_OPERATION.
BEGIN;
CREATE SCHEMA pgzx_hold_test;
CREATE FUNCTION pgzx_hold_test.managed(text) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_probe' LANGUAGE C;
CREATE FUNCTION pgzx_hold_test.native(text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN EXECUTE 'DECLARE native NO SCROLL CURSOR WITH HOLD FOR '||$1; END $$;
DO $$ DECLARE msg text; BEGIN
  BEGIN
    CREATE MATERIALIZED VIEW pgzx_hold_test.mv AS SELECT 1 AS n FROM pgzx_hold_test.native('SELECT 1');
    RAISE EXCEPTION 'native accepted restricted DECLARE';
  EXCEPTION WHEN SQLSTATE '42501' THEN msg := SQLERRM; END;
  BEGIN
    CREATE MATERIALIZED VIEW pgzx_hold_test.mv AS SELECT 1 AS n FROM pgzx_hold_test.managed('SELECT 1');
    RAISE EXCEPTION 'managed accepted restricted DECLARE';
  EXCEPTION WHEN SQLSTATE '42501' THEN IF SQLERRM IS DISTINCT FROM msg THEN RAISE; END IF; END;
END $$;
ROLLBACK;
-- A delegated DECLARE can be replaced before the utility hook returns.
CREATE FUNCTION pg_temp.hold_replace(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_replace' LANGUAGE C;
CREATE FUNCTION pg_temp.check_replace(scrolling boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c refcursor; n integer; BEGIN
  PERFORM pg_temp.hold_replace(scrolling);
  SELECT name INTO STRICT c FROM pg_cursors WHERE is_holdable AND is_scrollable = scrolling;
  FETCH NEXT FROM c INTO n;
  IF n IS DISTINCT FROM 99 THEN RAISE EXCEPTION 'replacement was changed'; END IF;
  CLOSE c;
END $$;
DO $$ BEGIN PERFORM pg_temp.check_replace(false); END $$;
DO $$ BEGIN PERFORM pg_temp.check_replace(true); END $$;
-- Even on assertion failure, never commit a portal damaged by ExecutorFinish.
BEGIN;
CREATE FUNCTION pg_temp.hold_close_probe(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_close_probe' LANGUAGE C;
DO $$ BEGIN
  PERFORM pg_temp.hold_open(true);
  BEGIN
    PERFORM pg_temp.hold_close_probe(false);
    RAISE EXCEPTION 'expected managed close failure';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM IS DISTINCT FROM 'held executor finish failed' THEN RAISE; END IF; END;
  IF NOT EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'lost parent portal'; END IF;
  PERFORM pg_temp.hold_close_probe(true);
  IF EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'failed close leaked'; END IF;
END $$;
ROLLBACK;
-- Caught external CLOSE must not leave a broken portal eligible for persistence.
CREATE FUNCTION pg_temp.hold_external_close() RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_external_close' LANGUAGE C;
BEGIN;
DO $$ BEGIN PERFORM pg_temp.hold_open(true); PERFORM pg_temp.hold_external_close(); END $$;
COMMIT;
DO $$ BEGIN
  IF EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'failed hold survived commit'; END IF;
  PERFORM pg_temp.hold_stale(true);
END $$;
\endif
-- The nested enum can change identity without changing its parent composite.
\if :pgzx_disposable
\set ON_ERROR_STOP on
BEGIN;
CREATE SCHEMA pgzx_hold_test;
CREATE TYPE pgzx_hold_test.mood AS ENUM ('ok','sad');
CREATE TYPE pgzx_hold_test.box AS (m pgzx_hold_test.mood, items integer[]);
CREATE FUNCTION pg_temp.hold_named_open(pgzx_hold_test.box) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_named_open' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_named_check() RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_named_check' LANGUAGE C;
DO $$ BEGIN PERFORM pg_temp.hold_named_open(ROW('sad','[-1:1]={4,NULL,6}')::pgzx_hold_test.box); END $$;
COMMIT;
BEGIN;
DO $$ DECLARE parent oid := 'pgzx_hold_test.box'::regtype; child oid := 'pgzx_hold_test.mood'::regtype; BEGIN
  PERFORM pg_temp.hold_named_check();
  IF parent <> 'pgzx_hold_test.box'::regtype OR child = 'pgzx_hold_test.mood'::regtype
    OR EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'nested OID change or cursor cleanup'; END IF;
END $$;
DROP FUNCTION pg_temp.hold_named_open(pgzx_hold_test.box),pg_temp.hold_named_check();
DROP TYPE pgzx_hold_test.box;
DROP TYPE pgzx_hold_test.mood,pgzx_hold_test.prior;
DROP SCHEMA pgzx_hold_test;
COMMIT;
\set ON_ERROR_STOP off
\endif
-- Session-wide cleanup belongs last: DISCARD ALL drops the temporary callbacks too.
DO $$ BEGIN PERFORM pg_temp.hold_open(false); PERFORM pg_temp.hold_open(true); END $$;
CLOSE ALL;
DO $$ BEGIN PERFORM pg_temp.hold_stale(false); PERFORM pg_temp.hold_stale(true); END $$;
DO $$ BEGIN PERFORM pg_temp.hold_open(false); END $$;
DISCARD ALL;
CREATE FUNCTION pg_temp.hold_next(boolean) RETURNS integer AS '$libdir/pgzx_unit','pgzx_hold_next' LANGUAGE C;
CREATE FUNCTION pg_temp.hold_close(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_close' LANGUAGE C;
DO $$ BEGIN
  BEGIN
    PERFORM pg_temp.hold_next(false);
    RAISE EXCEPTION 'held rows survived DISCARD ALL';
  EXCEPTION WHEN SQLSTATE 'XX000' THEN
    IF SQLERRM IS DISTINCT FROM 'Unexpected error: SPIClosed' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.hold_close(false);
  IF EXISTS (SELECT FROM pg_cursors WHERE is_holdable) THEN RAISE EXCEPTION 'held cursor survived DISCARD ALL'; END IF;
END $$;
-- Disconnect with a live held portal, then check a new backend in the same database.
CREATE FUNCTION pg_temp.hold_open(boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_hold_open' LANGUAGE C;
CREATE TEMP VIEW hold_source AS SELECT 1 AS n;
DO $$ BEGIN PERFORM pg_temp.hold_open(false); END $$;
SELECT pg_backend_pid() AS old_pid FROM pg_cursors WHERE is_holdable \gset
\connect -
SELECT 1 / (pg_backend_pid() <> :old_pid AND NOT EXISTS (SELECT FROM pg_cursors WHERE is_holdable))::int AS disconnected \gset
