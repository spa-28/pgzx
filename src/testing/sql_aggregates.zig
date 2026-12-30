const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const pg = pgzx.pg;

fn sum(s: ?i64, x: ?i32) ?i64 {
    return if (x) |n| (s orelse 0) + n else s;
}
fn result(s: ?i64) ?i64 {
    return s;
}
fn merge(left: ?i64, right: ?i64) ?i64 {
    return if (right) |r| (left orelse 0) + r else left;
}
const parts = .{
    .step = .{ .symbol = "pgzx_partial_step", .func = sum },
    .combine = .{ .symbol = "pgzx_partial_merge", .func = merge },
    .final = .{ .symbol = "pgzx_partial_final", .func = result },
};
fn guaranteedStep(state: ?i64, value: i32) i64 {
    return (state orelse 0) + value;
}
fn guaranteedMerge(left: ?i64, right: ?i64) i64 {
    return (left orelse 0) + (right orelse 0);
}
const guaranteedParts = .{
    .step = .{ .symbol = "pgzx_partial_guaranteed_step", .func = guaranteedStep },
    .combine = .{ .symbol = "pgzx_partial_guaranteed_merge", .func = guaranteedMerge },
    .final = .{ .symbol = "pgzx_partial_guaranteed_final", .func = result },
};

pub fn testAggregateSumGroupsAndNulls() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_step' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.pgzx_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_final' LANGUAGE C; " ++
        "CREATE AGGREGATE pg_temp.pgzx_sum(integer) (SFUNC=pg_temp.pgzx_step, STYPE=bigint, FINALFUNC=pg_temp.pgzx_final)", .{});
    var rows = try s.query("SELECT pg_temp.pgzx_sum(x), sum(x) FROM (VALUES (1),(NULL),(4)) v(x)", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(5, try rows.get(i64, 1));
    try std.testing.expectEqual(try rows.get(i64, 2), try rows.get(i64, 1));
    inline for (.{ "on", "off" }) |hashagg| {
        _ = try pgzx.spi.exec("SET LOCAL enable_hashagg=" ++ hashagg, .{});
        var groups = try s.query("SELECT count(*) FROM (SELECT g, pg_temp.pgzx_sum(x) got, sum(x) expected " ++
            "FROM (VALUES (1,1),(1,NULL),(1,4),(2,NULL),(2,NULL),(3,-7),(3,2)) v(g,x) GROUP BY GROUPING SETS ((g),())) t " ++
            "WHERE got IS DISTINCT FROM expected", .{});
        defer groups.deinit();
        try std.testing.expect(groups.next());
        try std.testing.expectEqual(0, try groups.get(i64, 1));
    }
    var empty = try s.query("SELECT pg_temp.pgzx_sum(x), sum(x) FROM (SELECT 1 x WHERE false) v", .{});
    defer empty.deinit();
    try std.testing.expect(empty.next());
    try std.testing.expectEqual(@as(?i64, null), try empty.get(?i64, 1));
    try std.testing.expectEqual(try empty.get(?i64, 2), try empty.get(?i64, 1));
}

pub fn testParallelAggregateSqlStateCallbacks() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_partial_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_partial_step' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_partial_merge(bigint,bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_partial_merge' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_partial_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_partial_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_partial_sum(integer) (SFUNC=pg_temp.pgzx_partial_step,STYPE=bigint,COMBINEFUNC=pg_temp.pgzx_partial_merge,FINALFUNC=pg_temp.pgzx_partial_final,PARALLEL=SAFE);
        \\CREATE FUNCTION pg_temp.pgzx_partial_text_step(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_partial_text_step' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_partial_text_merge(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_partial_text_merge' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_partial_text_final(text) RETURNS text AS '$libdir/pgzx_unit','pgzx_partial_text_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_partial_max(text) (SFUNC=pg_temp.pgzx_partial_text_step,STYPE=text,COMBINEFUNC=pg_temp.pgzx_partial_text_merge,FINALFUNC=pg_temp.pgzx_partial_text_final,PARALLEL=SAFE);
        \\CREATE AGGREGATE pg_temp.pgzx_partial_merge_probe(bigint) (SFUNC=pg_temp.pgzx_partial_merge,STYPE=bigint);
        \\CREATE AGGREGATE pg_temp.pgzx_partial_text_merge_probe(text) (SFUNC=pg_temp.pgzx_partial_text_merge,STYPE=text);
    , .{});
    var rows = try s.query(
        "SELECT count(*) FROM (" ++
            "SELECT pg_temp.pgzx_partial_sum(x) got,sum(x) expected FROM (SELECT NULL::integer x WHERE false) v UNION ALL " ++
            "SELECT pg_temp.pgzx_partial_sum(x),sum(x) FROM (VALUES (NULL::integer),(NULL)) v(x) UNION ALL " ++
            "SELECT pg_temp.pgzx_partial_sum(x),sum(x) FROM (VALUES (1),(NULL),(4)) v(x)" ++
            ") checks WHERE got IS DISTINCT FROM expected",
        .{},
    );
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(0, try rows.get(i64, 1));
    var groups = try s.query(
        "SELECT count(*) FROM (SELECT g,pg_temp.pgzx_partial_sum(x) got,sum(x) expected " ++
            "FROM (VALUES (1,1),(1,NULL),(1,4),(2,NULL),(2,NULL),(3,-7),(3,2)) v(g,x) GROUP BY g) checks " ++
            "WHERE got IS DISTINCT FROM expected",
        .{},
    );
    defer groups.deinit();
    try std.testing.expect(groups.next());
    try std.testing.expectEqual(0, try groups.get(i64, 1));
    var text = try s.query(
        "SELECT count(*) FROM (SELECT g,pg_temp.pgzx_partial_max(x) got,max(x) expected " ++
            "FROM (VALUES (1,'alpha'::text),(1,NULL),(1,'zebra'),(2,NULL),(2,'beta')) v(g,x) GROUP BY g) checks " ++
            "WHERE got IS DISTINCT FROM expected",
        .{},
    );
    defer text.deinit();
    try std.testing.expect(text.next());
    try std.testing.expectEqual(0, try text.get(i64, 1));
    var merged = try s.query(
        "SELECT count(*) WHERE " ++
            "(SELECT pg_temp.pgzx_partial_merge_probe(x ORDER BY n) FROM (VALUES (1,NULL::bigint),(2,NULL)) v(n,x)) IS DISTINCT FROM NULL::bigint OR " ++
            "(SELECT pg_temp.pgzx_partial_merge_probe(x ORDER BY n) FROM (VALUES (1,NULL::bigint),(2,4)) v(n,x)) IS DISTINCT FROM 4::bigint OR " ++
            "(SELECT pg_temp.pgzx_partial_merge_probe(x ORDER BY n) FROM (VALUES (1,4),(2,NULL::bigint)) v(n,x)) IS DISTINCT FROM 4::bigint OR " ++
            "(SELECT pg_temp.pgzx_partial_merge_probe(x ORDER BY n) FROM (VALUES (1,1),(2,4),(3,9)) v(n,x)) IS DISTINCT FROM 14::bigint",
        .{},
    );
    defer merged.deinit();
    try std.testing.expect(merged.next());
    try std.testing.expectEqual(0, try merged.get(i64, 1));
    var merged_text = try s.query(
        "SELECT count(*) WHERE " ++
            "(SELECT pg_temp.pgzx_partial_text_merge_probe(x ORDER BY n) FROM (VALUES (1,NULL::text),(2,NULL)) v(n,x)) IS DISTINCT FROM NULL::text OR " ++
            "(SELECT pg_temp.pgzx_partial_text_merge_probe(x ORDER BY n) FROM (VALUES (1,NULL::text),(2,'alpha')) v(n,x)) IS DISTINCT FROM 'alpha'::text OR " ++
            "(SELECT pg_temp.pgzx_partial_text_merge_probe(x ORDER BY n) FROM (VALUES (1,'zebra'::text),(2,NULL)) v(n,x)) IS DISTINCT FROM 'zebra'::text OR " ++
            "(SELECT pg_temp.pgzx_partial_text_merge_probe(x ORDER BY n) FROM (VALUES (1,'alpha'::text),(2,'zebra'),(3,'beta')) v(n,x)) IS DISTINCT FROM 'zebra'::text",
        .{},
    );
    defer merged_text.deinit();
    try std.testing.expect(merged_text.next());
    try std.testing.expectEqual(0, try merged_text.get(i64, 1));
}

fn textStep(state: ?[]const u8, value: ?[]const u8) !?[]const u8 {
    const x = value orelse return state;
    return try std.fmt.allocPrint(pgzx.mem.PGCurrentContextAllocator, "{s}{s}", .{ state orelse "", x });
}
fn textFinal(state: ?[]const u8) ?[]const u8 {
    return state;
}
fn textMaximum(left: ?[]const u8, right: ?[]const u8) ?[]const u8 {
    const r = right orelse return left;
    const l = left orelse return r;
    return if (std.mem.order(u8, l, r) == .lt) r else l;
}
fn textMaximumStep(state: ?[]const u8, value: ?[]const u8) ?[]const u8 {
    return textMaximum(state, value);
}
fn textMaximumMerge(fcinfo: pg.FunctionCallInfo, left: ?[]const u8, right: ?[]const u8) !?[]const u8 {
    if (fcinfo == null) return error.SqlTypeMismatch;
    return textMaximum(left, right);
}
const textParts = .{
    .step = .{ .symbol = "pgzx_partial_text_step", .func = textMaximumStep },
    .combine = .{ .symbol = "pgzx_partial_text_merge", .func = textMaximumMerge },
    .final = .{ .symbol = "pgzx_partial_text_final", .func = textFinal },
};
fn lengthFinal(state: ?[]const u8) ?i64 {
    return if (state) |v| @intCast(v.len) else null;
}
fn lastBytes(state: ?sql.Bytea, value: ?sql.Bytea) ?sql.Bytea {
    return value orelse state;
}
fn bytesFinal(state: ?sql.Bytea) ?sql.Bytea {
    return state;
}

pub fn testAggregateReferenceStateAndFinalTransformation() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_text_step(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_ag_text_step' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_text_final(text) RETURNS text AS '$libdir/pgzx_unit','pgzx_ag_text_final' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_length_final(text) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_ag_length_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_cat(text) (SFUNC=pg_temp.pgzx_text_step,STYPE=text,FINALFUNC=pg_temp.pgzx_text_final);
        \\CREATE AGGREGATE pg_temp.pgzx_cat_length(text) (SFUNC=pg_temp.pgzx_text_step,STYPE=text,FINALFUNC=pg_temp.pgzx_length_final);
        \\CREATE FUNCTION pg_temp.pgzx_bytes_step(bytea,bytea) RETURNS bytea AS '$libdir/pgzx_unit','pgzx_ag_bytes_step' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_bytes_final(bytea) RETURNS bytea AS '$libdir/pgzx_unit','pgzx_ag_bytes_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_last_bytes(bytea) (SFUNC=pg_temp.pgzx_bytes_step,STYPE=bytea,FINALFUNC=pg_temp.pgzx_bytes_final);
        \\CREATE TEMP TABLE pgzx_ag_toast(g integer,n integer,t text,b bytea);
        \\ALTER TABLE pgzx_ag_toast ALTER COLUMN t SET STORAGE EXTERNAL;
        \\ALTER TABLE pgzx_ag_toast ALTER COLUMN b SET STORAGE EXTERNAL;
        \\INSERT INTO pgzx_ag_toast SELECT i%5,i,CASE WHEN i%7=0 THEN NULL ELSE repeat(i::text,1000) END,
        \\  CASE WHEN i%7=0 THEN NULL ELSE decode(repeat(lpad(to_hex(i%256),2,'0'),12000),'hex') END FROM generate_series(1,150) i;
    , .{});
    var rows = try s.query("SELECT count(*) FROM (SELECT g,pg_temp.pgzx_cat(t ORDER BY n) got,string_agg(t,'' ORDER BY n) expected, " ++
        "pg_temp.pgzx_cat_length(t ORDER BY n) size,pg_temp.pgzx_last_bytes(b ORDER BY n) bytes, " ++
        "(array_agg(b ORDER BY n DESC) FILTER (WHERE b IS NOT NULL))[1] last FROM pgzx_ag_toast GROUP BY g) v " ++
        "WHERE got IS DISTINCT FROM expected OR size IS DISTINCT FROM octet_length(expected)::bigint OR bytes IS DISTINCT FROM last", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(0, try rows.get(i64, 1));
    var nulls = try s.query("SELECT pg_temp.pgzx_cat(x),pg_temp.pgzx_cat_length(x) FROM (VALUES (NULL::text),(NULL)) v(x)", .{});
    defer nulls.deinit();
    try std.testing.expect(nulls.next());
    try std.testing.expectEqual(@as(?[]const u8, null), try nulls.get(?[]const u8, 1));
    try std.testing.expectEqual(@as(?i64, null), try nulls.get(?i64, 2));
}

fn strictStep(fcinfo: pg.FunctionCallInfo, state: i64, value: i64) i64 {
    std.debug.assert(fcinfo != null);
    return state + value;
}
fn strictFinal(state: i64) i64 {
    return state + 100;
}
const strictParallelParts = .{
    .step = .{ .symbol = "pgzx_partial_strict_step", .func = strictStep },
    .combine = .{ .symbol = "pgzx_partial_strict_merge", .func = guaranteedMerge },
    .final = .{ .symbol = "pgzx_partial_strict_final", .func = result },
};

pub fn testAggregateStrictInitializationAndEmptyFinal() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_strict_step(bigint,bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_ag_strict_step' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_strict_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_ag_strict_final' LANGUAGE C STRICT;
        \\CREATE AGGREGATE pg_temp.pgzx_strict(bigint) (SFUNC=pg_temp.pgzx_strict_step,STYPE=bigint,FINALFUNC=pg_temp.pgzx_strict_final);
        \\CREATE AGGREGATE pg_temp.pgzx_initialized(bigint) (SFUNC=pg_temp.pgzx_strict_step,STYPE=bigint,FINALFUNC=pg_temp.pgzx_strict_final,INITCOND='10');
    , .{});
    var rows = try s.query("SELECT pg_temp.pgzx_strict(x), pg_temp.pgzx_initialized(x), sum(x)::bigint FROM (VALUES (1::bigint),(NULL),(4)) v(x)", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(105, try rows.get(i64, 1));
    try std.testing.expectEqual(115, try rows.get(i64, 2));
    try std.testing.expectEqual(try rows.get(i64, 3) + 100, try rows.get(i64, 1));
    inline for (.{ "SELECT NULL::bigint x WHERE false", "SELECT NULL::bigint x" }) |input| {
        var empty = try s.query("SELECT pg_temp.pgzx_strict(x),pg_temp.pgzx_initialized(x) FROM (" ++ input ++ ") v", .{});
        defer empty.deinit();
        try std.testing.expect(empty.next());
        try std.testing.expectEqual(@as(?i64, null), try empty.get(?i64, 1));
        try std.testing.expectEqual(110, try empty.get(i64, 2));
    }
}

// Test observations only; aggregate/group data lives exclusively in SQL state.
var cleaned = false;
fn wasCleaned() bool {
    return cleaned;
}
fn failingStep(state: ?i64, mode: i32) !?i64 {
    _ = state;
    cleaned = false;
    defer cleaned = true;
    switch (mode) {
        0 => return error.AggregateCallbackFailed,
        1 => _ = try sql.Numeric.parse("invalid aggregate numeric"),
        2 => {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
        },
        else => return error.UnexpectedNullValue,
    }
    return null;
}
fn failingFinal(state: ?i64) !?i64 {
    return failingStep(null, @intCast(state orelse 0));
}
fn borrowedStep(state: ?sql.Bytea, value: sql.Bytea) !?sql.Bytea {
    _ = state;
    _ = value;
    cleaned = false;
    defer cleaned = true;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT decode('00ff','hex')", .{});
    defer rows.deinit();
    if (!rows.next()) return error.MissingRow;
    return try rows.getBorrowed(sql.Bytea, 1);
}

pub fn testAggregateNativeContextAndMetadataGuards() !void {
    const boundary = @import("../pgzx/sql/aggregate.zig");
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(result, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(result, &call));
    var info: pg.FmgrInfo = std.mem.zeroes(pg.FmgrInfo);
    call.flinfo = &info;
    try std.testing.expectError(error.SqlAggregateContext, boundary.invoke(result, &call));
    var wrong = pg.Node{ .type = pg.T_TriggerData };
    call.context = &wrong;
    try std.testing.expectError(error.SqlAggregateContext, boundary.invoke(result, &call));
    // Native AggCheckCallContext sees the node tag only when no out-context is
    // requested. The shared validator must still reject absent FMGR metadata.
    var aggregate = pg.Node{ .type = pg.T_AggState };
    call.context = &aggregate;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(result, &call));
    info.fn_oid = 1;
    info.fn_retset = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(result, &call));
    info.fn_retset = false;
    info.fn_strict = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(result, &call));
}

comptime {
    sql.parallelAggregate(parts);
    sql.parallelAggregate(guaranteedParts);
    sql.parallelAggregate(textParts);
    sql.parallelAggregate(strictParallelParts);
    sql.aggregate("pgzx_step", sum, "pgzx_final", result);
    sql.aggregate("pgzx_ag_text_step", textStep, "pgzx_ag_text_final", textFinal);
    sql.aggregate("pgzx_ag_length_step", textStep, "pgzx_ag_length_final", lengthFinal);
    sql.aggregate("pgzx_ag_bytes_step", lastBytes, "pgzx_ag_bytes_final", bytesFinal);
    sql.aggregate("pgzx_ag_strict_step", strictStep, "pgzx_ag_strict_final", strictFinal);
    sql.aggregate("pgzx_ag_failing_step", failingStep, "pgzx_ag_failing_result", result);
    sql.aggregate("pgzx_ag_failing_sum", sum, "pgzx_ag_failing_final", failingFinal);
    sql.aggregate("pgzx_ag_borrowed_step", borrowedStep, "pgzx_ag_borrowed_final", bytesFinal);
    sql.function("pgzx_ag_cleaned", wasCleaned);
}
