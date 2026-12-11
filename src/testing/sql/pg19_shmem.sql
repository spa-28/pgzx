CREATE FUNCTION pgzx_test_shmem_write(integer) RETURNS void
AS '$libdir/pgzx_unit' LANGUAGE C STRICT;
CREATE FUNCTION pgzx_test_shmem_read() RETURNS integer
AS '$libdir/pgzx_unit' LANGUAGE C;

SELECT pg_backend_pid() AS writer_pid FROM pgzx_test_shmem_write(314159) \gset
\connect -reuse-previous=on postgres
SELECT pg_backend_pid() AS reader_pid, pgzx_test_shmem_read() AS read_value \gset
\echo PG19 shared hash: writer PID :writer_pid, reader PID :reader_pid, value :read_value

SELECT :reader_pid <> :writer_pid AND :read_value = 314159
    AND bool_and(pgzx_test_shmem_read() IS NOT DISTINCT FROM 314159) AS shared_hash_ok
FROM generate_series(1, 3) \gset
\if :shared_hash_ok
DROP FUNCTION pgzx_test_shmem_write(integer), pgzx_test_shmem_read();
\else
DO $$ BEGIN RAISE EXCEPTION 'expected a different reader backend and shared hash value 314159 on every read'; END $$;
\endif
