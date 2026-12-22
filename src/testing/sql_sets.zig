const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const pg = pgzx.pg;

var entered: i32 = 0;
var cleaned = false;
fn calls() i32 {
    return entered;
}
fn wasCleaned() bool {
    return cleaned;
}

fn series(out: *sql.SetOf(i32), n: i32) !void {
    entered += 1;
    var i: i32 = 0;
    while (i < n) : (i += 1) try out.put(i);
}

const Labeled = struct { n: i32, label: ?[]const u8 };
fn labels(out: *sql.SetOf(Labeled), n: i32) !void {
    entered += 1;
    var i: i32 = 0;
    while (i < n) : (i += 1) try out.put(.{ .n = i, .label = if (@mod(i, 2) == 0) "label" else null });
}

pub fn testMaterializedSeriesAndTable() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_series' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.pgzx_labels(integer) RETURNS TABLE(n integer,label text) AS '$libdir/pgzx_unit','pgzx_labels' LANGUAGE C", .{});
    var rows = try s.query("SELECT (SELECT array_agg(v ORDER BY v) FROM pg_temp.pgzx_series(3) v) = '{0,1,2}'::int4[], " ++
        "(SELECT count(*) FROM pg_temp.pgzx_series(0)), " ++
        "(SELECT array_agg(n ORDER BY n) FROM pg_temp.pgzx_labels(3)) = '{0,1,2}'::int4[], " ++
        "(SELECT array_agg(label ORDER BY n) FROM pg_temp.pgzx_labels(3)) IS NOT DISTINCT FROM ARRAY['label',NULL,'label']", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect(try rows.get(bool, 1));
    try std.testing.expectEqual(0, try rows.get(i64, 2));
    try std.testing.expect(try rows.get(bool, 3));
    try std.testing.expect(try rows.get(bool, 4));
}

const scalar_cases = .{
    .{ bool, "bool", "true" },
    .{ i16, "int2", "7::int2" },
    .{ i32, "int4", "42" },
    .{ i64, "int8", "9007199254740993::int8" },
    .{ f32, "float4", "1.25::float4" },
    .{ f64, "float8", "(-1.5)::float8" },
    .{ []const u8, "text", "'first'::text" },
    .{ sql.Bytea, "bytea", "decode('00ff00','hex')" },
    .{ sql.Uuid, "uuid", "'00010203-0405-0607-0809-0a0b0c0d0e0f'::uuid" },
    .{ sql.Oid, "oid", "42::oid" },
    .{ sql.Char, "\"char\"", "'a'::\"char\"" },
    .{ sql.Name, "name", "'first'::name" },
    .{ sql.Jsonb, "jsonb", "'null'::jsonb" },
    .{ sql.Numeric, "numeric", "9007199254740993.0100::numeric" },
    .{ sql.Date, "date", "'1999-12-31'::date" },
    .{ sql.Time, "time", "'23:59:59.999999'::time" },
    .{ sql.Timestamp, "timestamp", "'1999-12-31 23:59:59.999999'::timestamp" },
    .{ sql.TimestampTz, "timestamptz", "'2000-01-01 02:00:00+02'::timestamptz" },
    .{ sql.Array(i32), "int4[]", "'[0:1][-2:-1]={{1,NULL},{3,4}}'::int4[]" },
    .{ sql.Array([]const u8), "text[]", "ARRAY['first',NULL,repeat('z',20000)]" },
    .{ sql.Array(sql.Jsonb), "jsonb[]", "ARRAY['null',NULL,'{}']::jsonb[]" },
};

pub fn testSetScalarWrappersNativeValuesAndArrays() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    inline for (scalar_cases, 0..) |e, i| {
        const name = "pgzx_sets_echo_" ++ std.fmt.comptimePrint("{d}", .{i});
        _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp." ++ name ++ "(" ++ e[1] ++ ") RETURNS SETOF " ++ e[1] ++
            " AS '$libdir/pgzx_unit','" ++ name ++ "' LANGUAGE C", .{});
        var rows = try s.query("SELECT (SELECT count(*) FROM pg_temp." ++ name ++ "(" ++ e[2] ++ ") v WHERE v IS NOT DISTINCT FROM " ++ e[2] ++ "), " ++
            "(SELECT count(*) FROM pg_temp." ++ name ++ "(NULL) v WHERE v IS NULL), " ++
            "(SELECT count(*) FROM (SELECT pg_temp." ++ name ++ "(" ++ e[2] ++ ") v) t WHERE v IS NOT DISTINCT FROM " ++ e[2] ++ ")", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(2, try rows.get(i64, 1));
        try std.testing.expectEqual(3, try rows.get(i64, 2));
        try std.testing.expectEqual(2, try rows.get(i64, 3));
    }
}

const OneColumn = struct { n: i32 };
fn oneColumn(out: *sql.SetOf(OneColumn), n: i32) !void {
    var i: i32 = 0;
    while (i < n) : (i += 1) try out.put(.{ .n = i });
}

pub fn testSetSingleColumnTableAndScalarTargetList() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_sets_one(integer) RETURNS TABLE(n integer) AS '$libdir/pgzx_unit','pgzx_sets_one' LANGUAGE C", .{});
    var rows = try s.query("SELECT (SELECT array_agg(n ORDER BY n) FROM pg_temp.pgzx_sets_one(3)) = '{0,1,2}'::int4[], " ++
        "(SELECT array_agg(n ORDER BY n) FROM (SELECT pg_temp.pgzx_sets_one(3) n) t) = '{0,1,2}'::int4[], " ++
        "(SELECT count(*) FROM pg_temp.pgzx_sets_one(0))", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect(try rows.get(bool, 1));
    try std.testing.expect(try rows.get(bool, 2));
    try std.testing.expectEqual(0, try rows.get(i64, 3));
}

const NativeRow = struct { json: sql.Jsonb, number: sql.Numeric, items: sql.Array([]const u8), bytes: sql.Bytea, day: sql.Date };
fn nativeRows(out: *sql.SetOf(NativeRow), json: sql.Jsonb, number: sql.Numeric, items: sql.Array([]const u8), bytes: sql.Bytea) !void {
    entered += 1;
    try out.put(.{ .json = json, .number = number, .items = items, .bytes = bytes, .day = .{ .value = -1 } });
    try out.put(.{ .json = try sql.Jsonb.parse("{}"), .number = try sql.Numeric.parse("-2.0000"), .items = try sql.Array([]const u8).init(&.{}, &.{}, &.{}), .bytes = try sql.Bytea.fromSlice(&.{ 255, 0 }), .day = .{ .value = 0 } });
}

fn nativeEmpty(out: *sql.SetOf(NativeRow), value: ?sql.Numeric) void {
    entered += 1;
    _ = out;
    _ = value;
}

pub fn testSetNativeTableColumnsAndTargetList() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_sets_native(jsonb,numeric,text[],bytea) " ++
        "RETURNS TABLE(j jsonb,n numeric,a text[],b bytea,d date) AS '$libdir/pgzx_unit','pgzx_sets_native' LANGUAGE C", .{});
    var rows = try s.query("SELECT (SELECT count(*) FROM pg_temp.pgzx_sets_native('null',9007199254740993.0100,ARRAY['x',NULL],decode('00ff','hex')) " ++
        "WHERE j = 'null'::jsonb AND n = 9007199254740993.0100 AND a IS NOT DISTINCT FROM ARRAY['x',NULL] AND b = decode('00ff','hex') AND d = '1999-12-31'), " ++
        "(SELECT count(*) FROM (SELECT (pg_temp.pgzx_sets_native('null',1,ARRAY['x'],decode('00','hex'))).*) t " ++
        "WHERE j = '{}'::jsonb AND n = -2 AND a = '{}'::text[] AND b = decode('ff00','hex') AND d = '2000-01-01')", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(1, try rows.get(i64, 1));
    try std.testing.expectEqual(1, try rows.get(i64, 2));
}

pub fn testSetRejectsConstrainedCompositeAndRecordBeforeCallback() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE TYPE pg_temp.pgzx_sets_limited AS (j jsonb,n numeric(3,0),a text[],b bytea,d date);
        \\CREATE FUNCTION pg_temp.pgzx_sets_limited(jsonb,numeric,text[],bytea) RETURNS SETOF pg_temp.pgzx_sets_limited AS '$libdir/pgzx_unit','pgzx_sets_native' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_sets_limited_empty(numeric) RETURNS SETOF pg_temp.pgzx_sets_limited AS '$libdir/pgzx_unit','pgzx_sets_native_empty' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_sets_record(jsonb,numeric,text[],bytea) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_sets_native' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_sets_record_empty(numeric) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_sets_native_empty' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_sets_calls() RETURNS integer AS '$libdir/pgzx_unit','pgzx_sets_calls' LANGUAGE C;
        \\DO $$
        \\DECLARE q text; before_calls integer := pg_temp.pgzx_sets_calls();
        \\BEGIN
        \\  FOREACH q IN ARRAY ARRAY[
        \\    'SELECT * FROM pg_temp.pgzx_sets_limited_empty(NULL)', 'SELECT pg_temp.pgzx_sets_limited_empty(NULL)',
        \\    'SELECT * FROM pg_temp.pgzx_sets_limited_empty(1000)', 'SELECT pg_temp.pgzx_sets_limited_empty(1000)',
        \\    'SELECT * FROM pg_temp.pgzx_sets_limited(''{}'',1000,ARRAY[''x''],decode(''00'',''hex''))',
        \\    'SELECT pg_temp.pgzx_sets_limited(''{}'',1000,ARRAY[''x''],decode(''00'',''hex''))',
        \\    'SELECT * FROM pg_temp.pgzx_sets_record(''{}'',1000,ARRAY[''x''],decode(''00'',''hex'')) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)',
        \\    'SELECT * FROM pg_temp.pgzx_sets_record_empty(NULL) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)',
        \\    'SELECT * FROM pg_temp.pgzx_sets_record_empty(1000) AS r(j jsonb,n numeric(3,0),a text[],b bytea,d date)'
        \\  ] LOOP
        \\    BEGIN EXECUTE q; RAISE EXCEPTION 'constrained SRF declaration accepted: %',q;
        \\    EXCEPTION WHEN datatype_mismatch THEN NULL; END;
        \\    IF pg_temp.pgzx_sets_calls() <> before_calls THEN RAISE EXCEPTION 'constrained declaration invoked callback: %',q; END IF;
        \\  END LOOP;
        \\  IF (SELECT count(*) FROM pg_temp.pgzx_sets_record('{}',1000,ARRAY['x'],decode('00','hex')) AS r(j jsonb,n numeric,a text[],b bytea,d date)) <> 2
        \\     OR EXISTS (SELECT FROM pg_temp.pgzx_sets_record_empty(NULL) AS r(j jsonb,n numeric,a text[],b bytea,d date)) THEN
        \\    RAISE EXCEPTION 'unconstrained record failed';
        \\  END IF;
        \\END $$;
    , .{});
}

fn bounded(out: *sql.SetOf([]const u8), n: i32) !void {
    var bytes: [65536]u8 = undefined;
    const context = pg.CurrentMemoryContext;
    var first: usize = 0;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        @memset(&bytes, if (@mod(i, 2) == 0) 'a' else 'b');
        try out.put(&bytes);
        try std.testing.expectEqual(context, pg.CurrentMemoryContext);
        const used = pg.MemoryContextMemAllocated(context, true);
        if (i == 0) first = used;
        try std.testing.expect(used <= first + 65536);
    }
}

pub fn testSetScratchBoundedAndVariableWidthCopied() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_sets_bounded(integer) RETURNS SETOF text AS '$libdir/pgzx_unit','pgzx_sets_bounded' LANGUAGE C; SET LOCAL work_mem='64kB'", .{});
    var rows = try s.query("SELECT count(*), count(*) FILTER (WHERE v = repeat('a',65536)), count(*) FILTER (WHERE v = repeat('b',65536)) " ++
        "FROM pg_temp.pgzx_sets_bounded(150) v", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(150, try rows.get(i64, 1));
    try std.testing.expectEqual(75, try rows.get(i64, 2));
    try std.testing.expectEqual(75, try rows.get(i64, 3));
    var target = try s.query("SELECT count(*) FROM (SELECT pg_temp.pgzx_sets_bounded(150) v) t WHERE length(v) = 65536", .{});
    defer target.deinit();
    try std.testing.expect(target.next());
    try std.testing.expectEqual(150, try target.get(i64, 1));
}

fn failing(out: *sql.SetOf([]const u8), mode: i32) !void {
    cleaned = false;
    defer cleaned = true;
    try out.put("before error");
    switch (mode) {
        0 => return error.SetCallbackFailed,
        1 => _ = try sql.Numeric.parse("invalid numeric"),
        2 => try out.put("invalid\x00text"),
        else => {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
        },
    }
}

fn borrowed(out: *sql.SetOf(sql.Jsonb)) !void {
    cleaned = false;
    defer cleaned = true;
    var stale: sql.Jsonb = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var rows = try s.query("SELECT '{\"x\":1}'::jsonb", .{});
        defer rows.deinit();
        if (!rows.next()) return error.MissingRow;
        stale = try rows.getBorrowed(sql.Jsonb, 1);
    }
    try out.put(stale);
}

fn noError(out: *sql.SetOf(i32), fcinfo: pg.FunctionCallInfo) void {
    std.debug.assert(fcinfo != null);
    entered += 1;
    _ = out;
}

pub fn testSetNativeContextGuardsBeforeCastOrCallback() !void {
    const boundary = @import("../pgzx/sql/set.zig");
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noError, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noError, &call));
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_sets_guard() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_sets_void' LANGUAGE C", .{});
    var rows = try s.query("SELECT 'pg_temp.pgzx_sets_guard()'::regprocedure::oid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    var info: pg.FmgrInfo = undefined;
    try pgzx.err.wrap(pg.fmgr_info, .{ (try rows.get(sql.Oid, 1)).value, &info });
    call.flinfo = &info;
    const before = entered;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    var wrong = pg.Node{ .type = pg.T_TriggerData };
    call.resultinfo = &wrong;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    var result: pg.ReturnSetInfo = std.mem.zeroes(pg.ReturnSetInfo);
    result.type = pg.T_ReturnSetInfo;
    call.resultinfo = @ptrCast(&result);
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    var context: pg.ExprContext = std.mem.zeroes(pg.ExprContext);
    result.econtext = &context;
    result.allowedModes = pg.SFRM_Materialize;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    context.type = pg.T_ExprContext;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    context.ecxt_per_query_memory = pg.CurrentMemoryContext;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    const desc = try pgzx.err.wrap(pg.CreateTemplateTupleDesc, .{@as(c_int, 1)});
    defer pg.FreeTupleDesc(desc);
    try pgzx.err.wrap(pg.TupleDescInitEntry, .{ desc, @as(pg.AttrNumber, 1), "value", @as(pg.Oid, pg.TEXTOID), @as(i32, -1), @as(c_int, 0) });
    result.expectedDesc = desc;
    result.allowedModes = pg.SFRM_ValuePerCall;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(noError, &call));
    result.allowedModes = pg.SFRM_Materialize;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noError, &call));
    try pgzx.err.wrap(pg.TupleDescInitEntry, .{ desc, @as(pg.AttrNumber, 1), "value", @as(pg.Oid, pg.INT4OID), @as(i32, 0), @as(c_int, 0) });
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noError, &call));
    try std.testing.expectEqual(before, entered);
    try std.testing.expect(result.setResult == null and result.setDesc == null);
}

comptime {
    @setEvalBranchQuota(100000);
    _ = @sizeOf(sql.SetOf(i32));
    sql.setFunction("pgzx_series", series);
    sql.setFunction("pgzx_labels", labels);
    sql.setFunction("pgzx_sets_native", nativeRows);
    sql.setFunction("pgzx_sets_native_empty", nativeEmpty);
    sql.setFunction("pgzx_sets_one", oneColumn);
    sql.setFunction("pgzx_sets_bounded", bounded);
    sql.setFunction("pgzx_sets_failing", failing);
    sql.setFunction("pgzx_sets_borrowed", borrowed);
    sql.setFunction("pgzx_sets_void", noError);
    sql.function("pgzx_sets_calls", calls);
    sql.function("pgzx_sets_cleaned", wasCleaned);
    for (scalar_cases, 0..) |e, i| {
        const T = e[0];
        const Callbacks = struct {
            fn echo(value: ?T, out: *sql.SetOf(?T)) !void {
                entered += 1;
                try out.put(value);
                try out.put(null);
                try out.put(value);
            }
        };
        sql.setFunction("pgzx_sets_echo_" ++ std.fmt.comptimePrint("{d}", .{i}), Callbacks.echo);
    }
}
