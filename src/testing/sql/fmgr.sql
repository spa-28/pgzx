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
