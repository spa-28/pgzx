\echo Use "CREATE EXTENSION my_extension" to load this file. \quit
-- Template adapted by the spa-28/pgzx maintainers from xataio/pgzx.
CREATE FUNCTION hello() RETURNS TEXT
AS '$libdir/my_extension'
LANGUAGE C IMMUTABLE;

