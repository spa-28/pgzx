const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const pg = pgzx.pg;
const moving = @import("../pgzx/sql/moving.zig");
const ordinary = @import("../pgzx/sql/aggregate.zig");
const managed_boundary = @import("../pgzx/sql/aggregate_state.zig");

// Observations only: all aggregate state belongs to PostgreSQL.
var plain_calls: i32 = 0;
var forward_calls: i32 = 0;
var applied_calls: i32 = 0;
var restart_calls: i32 = 0;
var replay_calls: i32 = 0;
var seen: [32]bool = @splat(false);
var restart_enabled = true;

fn reset(enabled: bool) void {
    plain_calls = 0;
    forward_calls = 0;
    applied_calls = 0;
    restart_calls = 0;
    replay_calls = 0;
    seen = @splat(false);
    restart_enabled = enabled;
}
fn count(which: i32) i32 {
    return switch (which) {
        0 => plain_calls,
        1 => forward_calls,
        2 => applied_calls,
        3 => restart_calls,
        4 => replay_calls,
        else => -1,
    };
}
fn add(s: i32, x: i32) i32 {
    plain_calls += 1;
    return s + x;
}
fn enter(s: i32, x: i32) i32 {
    forward_calls += 1;
    if (x >= 0 and x < seen.len) {
        const i: usize = @intCast(x);
        if (seen[i]) replay_calls += 1;
        seen[i] = true;
    }
    return s + x;
}
fn finish(s: ?i32) ?i32 {
    return s;
}
fn remove(s: i32, x: i32) sql.Inverse(i32) {
    if (restart_enabled and x == 2) {
        restart_calls += 1;
        return .restart;
    }
    applied_calls += 1;
    return .{ .applied = s - x };
}
const parts = .{
    .plain = .{ .step = .{ .symbol = "pgzx_win_add", .func = add }, .final = .{ .symbol = "pgzx_win_final", .func = finish } },
    .moving = .{ .step = .{ .symbol = "pgzx_win_enter", .func = enter }, .inverse = .{ .symbol = "pgzx_win_leave", .func = remove } },
};

pub fn testMovingSqlStateSelectionRestartAndReplay() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_win_add(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_add' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_final(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_final' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_enter(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_enter' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_leave(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_leave' LANGUAGE C STRICT;
        \\CREATE AGGREGATE pg_temp.pgzx_win(integer) (SFUNC=pg_temp.pgzx_win_add, STYPE=integer, FINALFUNC=pg_temp.pgzx_win_final, MSFUNC=pg_temp.pgzx_win_enter, MINVFUNC=pg_temp.pgzx_win_leave, MSTYPE=integer);
    , .{});
    inline for (.{ false, true }) |restart| {
        reset(restart);
        var rows = try s.query(
            \\WITH v AS (SELECT i, i AS x FROM generate_series(1,8) i),
            \\w AS (SELECT i,pg_temp.pgzx_win(x) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM v)
            \\SELECT count(*) FROM w WHERE got IS DISTINCT FROM (SELECT sum(x) FROM v WHERE v.i BETWEEN w.i-2 AND w.i)
        , .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(0, try rows.get(i64, 1));
        try std.testing.expectEqual(0, plain_calls);
        try std.testing.expect(forward_calls > 0 and applied_calls > 0);
        try std.testing.expectEqual(if (restart) @as(i32, 1) else 0, restart_calls);
        // Strict initialization reuses the first row without calling enter.
        // Row 4 was retained at restart and must actually enter a second time.
        try std.testing.expectEqual(if (restart) @as(i32, 1) else 0, replay_calls);
    }
    inline for (.{ "", " OVER ()", " OVER (ORDER BY n ROWS UNBOUNDED PRECEDING)" }) |window| {
        reset(false);
        var rows = try s.query("SELECT pg_temp.pgzx_win(x)" ++ window ++ " FROM (VALUES (1,1),(2,NULL),(3,4)) v(n,x)", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(0, forward_calls);
        try std.testing.expectEqual(0, applied_calls);
        try std.testing.expect(plain_calls > 0);
    }
}

fn nullableAdd(s: ?i32, x: ?i32) ?i32 {
    plain_calls += 1;
    return if (x) |n| (s orelse 0) + n else s;
}
const nullable_parts = .{
    .plain = .{ .step = .{ .symbol = "pgzx_win_nullable_add", .func = nullableAdd }, .final = .{ .symbol = "pgzx_win_nullable_result", .func = finish } },
    .moving = .{
        .step = .{ .symbol = "pgzx_win_nullable_enter", .func = enter },
        .inverse = .{ .symbol = "pgzx_win_nullable_leave", .func = remove },
        .final = .{ .symbol = "pgzx_win_nullable_final", .func = finish },
    },
};

pub fn testMovingNullablePlainAndOptionalMovingFinal() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_win_nullable_add(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_nullable_add' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_nullable_result(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_nullable_result' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_nullable_enter(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_nullable_enter' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_nullable_leave(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_nullable_leave' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_nullable_final(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_nullable_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_win_nullable(integer) (SFUNC=pg_temp.pgzx_win_nullable_add,STYPE=integer,FINALFUNC=pg_temp.pgzx_win_nullable_result,MSFUNC=pg_temp.pgzx_win_nullable_enter,MINVFUNC=pg_temp.pgzx_win_nullable_leave,MSTYPE=integer,MFINALFUNC=pg_temp.pgzx_win_nullable_final);
    , .{});
    reset(false);
    var rows = try s.query(
        \\WITH v AS (SELECT * FROM (VALUES (1,NULL::integer),(2,NULL),(3,2),(4,0),(5,5),(6,NULL)) t(i,x)),
        \\w AS (SELECT i,pg_temp.pgzx_win_nullable(x) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) got FROM v)
        \\SELECT count(*) FROM w WHERE got IS DISTINCT FROM (SELECT sum(x) FROM v WHERE v.i BETWEEN w.i-1 AND w.i)
    , .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(0, try rows.get(i64, 1));
    var plain = try s.query("SELECT pg_temp.pgzx_win_nullable(x) FROM (VALUES (1),(NULL),(4)) v(x)", .{});
    defer plain.deinit();
    try std.testing.expect(plain.next());
    try std.testing.expectEqual(5, try plain.get(i32, 1));
    try std.testing.expectEqual(3, plain_calls);
}

// Distinct SQL states and a plain SQL-4B descriptor, including optional MFINAL.
fn wideEnter(_: pg.FunctionCallInfo, s: ?i64, x: i32) !i64 {
    return (s orelse 0) + x;
}
fn wideRemove(s: i64, _: pg.FunctionCallInfo, x: i32) !sql.Inverse(i64) {
    return .{ .applied = s - x };
}
fn narrowFinal(_: pg.FunctionCallInfo, s: ?i64) !?i32 {
    return if (s) |n| @intCast(n) else null;
}
fn combine(a: i32, b: i32) i32 {
    return a + b;
}
const wide_parts = .{
    .plain = .{
        .step = .{ .symbol = "pgzx_win_wide_plain", .func = add },
        .combine = .{ .symbol = "pgzx_win_combine", .func = combine },
        .final = .{ .symbol = "pgzx_win_wide_result", .func = finish },
    },
    .moving = .{
        .step = .{ .symbol = "pgzx_win_wide_enter", .func = wideEnter },
        .inverse = .{ .symbol = "pgzx_win_wide_leave", .func = wideRemove },
        .final = .{ .symbol = "pgzx_win_wide_final", .func = narrowFinal },
    },
};

fn textEnter(fcinfo: pg.FunctionCallInfo, s: []const u8, x: []const u8) ![]const u8 {
    try std.testing.expect(fcinfo != null);
    return std.fmt.allocPrint(pgzx.mem.PGCurrentContextAllocator, "{s}{s}", .{ s, x });
}
fn textRemove(s: []const u8, x: []const u8) !sql.Inverse([]const u8) {
    if (!std.mem.startsWith(u8, s, x)) return error.InvalidTextState;
    return .{ .applied = s[x.len..] };
}
fn textFinal(s: ?[]const u8) ?[]const u8 {
    return s;
}
const text_parts = .{
    .plain = .{ .step = .{ .symbol = "pgzx_win_text_add", .func = textEnter }, .final = .{ .symbol = "pgzx_win_text_result", .func = textFinal } },
    .moving = .{
        .step = .{ .symbol = "pgzx_win_text_enter", .func = textEnter },
        .inverse = .{ .symbol = "pgzx_win_text_leave", .func = textRemove },
        .final = .{ .symbol = "pgzx_win_text_final", .func = textFinal },
    },
};

pub fn testMovingIndependentSqlStatesAndByReferenceResults() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_win_wide_plain(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_wide_plain' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_combine(integer,integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_combine' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_wide_result(integer) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_wide_result' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_wide_enter(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_win_wide_enter' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_wide_leave(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_win_wide_leave' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_wide_final(bigint) RETURNS integer AS '$libdir/pgzx_unit','pgzx_win_wide_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_win_wide(integer) (SFUNC=pg_temp.pgzx_win_wide_plain,STYPE=integer,COMBINEFUNC=pg_temp.pgzx_win_combine,FINALFUNC=pg_temp.pgzx_win_wide_result,MSFUNC=pg_temp.pgzx_win_wide_enter,MINVFUNC=pg_temp.pgzx_win_wide_leave,MSTYPE=bigint,MFINALFUNC=pg_temp.pgzx_win_wide_final);
        \\CREATE FUNCTION pg_temp.pgzx_win_text_add(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_text_add' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_text_result(text) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_text_result' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_win_text_enter(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_text_enter' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_text_leave(text,text) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_text_leave' LANGUAGE C STRICT;
        \\CREATE FUNCTION pg_temp.pgzx_win_text_final(text) RETURNS text AS '$libdir/pgzx_unit','pgzx_win_text_final' LANGUAGE C;
        \\CREATE AGGREGATE pg_temp.pgzx_win_text(text) (SFUNC=pg_temp.pgzx_win_text_add,STYPE=text,FINALFUNC=pg_temp.pgzx_win_text_result,MSFUNC=pg_temp.pgzx_win_text_enter,MINVFUNC=pg_temp.pgzx_win_text_leave,MSTYPE=text,MFINALFUNC=pg_temp.pgzx_win_text_final);
    , .{});
    var wide = try s.query(
        \\WITH v AS (SELECT i FROM generate_series(1,30) i),
        \\w AS (SELECT i,pg_temp.pgzx_win_wide(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM v)
        \\SELECT count(*) FROM w WHERE got IS DISTINCT FROM (SELECT sum(i) FROM v WHERE v.i BETWEEN w.i-2 AND w.i)
    , .{});
    defer wide.deinit();
    try std.testing.expect(wide.next());
    try std.testing.expectEqual(0, try wide.get(i64, 1));
    var text = try s.query(
        \\WITH v AS (SELECT i,repeat(i::text,1000) x FROM generate_series(1,1000) i),
        \\w AS (SELECT i,pg_temp.pgzx_win_text(x) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) got FROM v)
        \\SELECT count(*) FROM w WHERE got IS DISTINCT FROM (SELECT string_agg(x,'' ORDER BY i) FROM v WHERE v.i BETWEEN w.i-2 AND w.i)
    , .{});
    defer text.deinit();
    try std.testing.expect(text.next());
    try std.testing.expectEqual(0, try text.get(i64, 1));
}

pub fn testMovingNativeContextAndMetadataGuards() !void {
    try std.testing.expectError(error.SqlTypeMismatch, moving.invokeInverse(remove, i32, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, moving.invokeInverse(remove, i32, &call));
    var info: pg.FmgrInfo = std.mem.zeroes(pg.FmgrInfo);
    call.flinfo = &info;
    try std.testing.expectError(error.SqlAggregateContext, moving.invokeInverse(remove, i32, &call));
    var wrong = pg.Node{ .type = pg.T_TriggerData };
    call.context = &wrong;
    try std.testing.expectError(error.SqlAggregateContext, moving.invokeInverse(remove, i32, &call));
    var agg = pg.Node{ .type = pg.T_AggState };
    call.context = &agg;
    try std.testing.expectError(error.SqlAggregateContext, moving.invokeInverse(remove, i32, &call));
    try std.testing.expectError(error.SqlAggregateContext, ordinary.invokeWithContext(enter, &call, .window));
    var window = pg.Node{ .type = pg.T_WindowAggState };
    call.context = &window;
    try std.testing.expectError(error.SqlAggregateContext, ordinary.invoke(finish, &call));
    try std.testing.expectError(error.SqlTypeMismatch, ordinary.invokeWithContext(finish, &call, .aggregate_or_window));
    try std.testing.expectError(error.SqlTypeMismatch, moving.invokeInverse(remove, i32, &call));
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT 'pg_catalog.int4eq(integer,integer)'::regprocedure::oid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    info.fn_oid = (try rows.get(sql.Oid, 1)).value;
    call.nargs = 2;
    // There is no argument storage: the wrong result OID must be checked first.
    try std.testing.expectError(error.SqlTypeMismatch, moving.invokeInverse(remove, i32, &call));
    info.fn_retset = true;
    try std.testing.expectError(error.SqlTypeMismatch, moving.invokeInverse(remove, i32, &call));
}

// Error-union callbacks, FCInfo injection and defer must survive native ERROR.
var fault_role: i32 = 0;
var fault_mode: i32 = 0;
var cleaned = false;
fn fault(role: i32, mode: i32) void {
    fault_role = role;
    fault_mode = mode;
    cleaned = false;
}
fn wasCleaned() bool {
    return cleaned;
}
fn fail(role: i32) !void {
    if (fault_role != role) return;
    defer cleaned = true;
    switch (fault_mode) {
        0 => return error.MovingCallbackFailed,
        1, 4 => _ = try sql.Numeric.parse("invalid moving numeric"),
        5 => _ = sql.Numeric.parse("invalid moving numeric") catch return error.MovingCallbackFailed,
        2 => {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
        },
        else => return error.UnexpectedNullValue,
    }
}
fn errorEnter(_: pg.FunctionCallInfo, s: i32, x: i32) !i32 {
    try fail(1);
    return s + x;
}
fn errorRemove(s: i32, x: i32, _: pg.FunctionCallInfo) !sql.Inverse(i32) {
    fail(2) catch |e| {
        if (fault_mode == 4 and e == error.PGErrorStack) return .restart;
        return e;
    };
    return .{ .applied = s - x };
}
fn errorFinal(s: ?i32) !?i32 {
    try fail(3);
    return s;
}
const error_parts = .{
    .plain = .{ .step = .{ .symbol = "pgzx_win_error_plain", .func = add }, .final = .{ .symbol = "pgzx_win_error_result", .func = finish } },
    .moving = .{
        .step = .{ .symbol = "pgzx_win_error_enter", .func = errorEnter },
        .inverse = .{ .symbol = "pgzx_win_error_leave", .func = errorRemove },
        .final = .{ .symbol = "pgzx_win_error_final", .func = errorFinal },
    },
};

const ManagedWindow = struct {
    const Total = struct { n: i64 = 0, count: usize = 0 };
    const Managed = sql.AggregateState(Total);
    fn enter(s: *Managed, x: ?i32) void {
        if (s.value == null) s.value = .{};
        if (x) |v| {
            s.value.?.n += v;
            s.value.?.count += 1;
        }
    }
    fn leave(s: *Managed, x: ?i32) sql.Inverse(void) {
        if (x) |v| {
            if (v == 2) return .restart;
            s.value.?.n -= v;
            s.value.?.count -= 1;
        }
        return .applied;
    }
    fn total(s: ?*const Total) ?i64 {
        const v = s orelse return null;
        return if (v.count == 0) null else v.n;
    }
    // Plain state may remain absent; it has no moving non-NULL guarantee.
    fn plain(s: *Managed, x: ?i32, _: pg.FunctionCallInfo) !void {
        if (x != null) ManagedWindow.enter(s, x);
    }
    fn plainFinal(_: pg.FunctionCallInfo, s: ?*const Total) !?i64 {
        return total(s);
    }
};
fn sumNullable(s: ?i64, x: ?i32) ?i64 {
    return if (x) |n| (s orelse 0) + n else s;
}
fn sumFinal(s: ?i64) ?i64 {
    return s;
}
fn narrowTotal(s: ?i32) ?i64 {
    return if (s) |n| n else null;
}
const sql_managed = .{
    .plain = .{ .step = .{ .symbol = "pgzx_sm_step", .func = sumNullable }, .final = .{ .symbol = "pgzx_sm_final", .func = sumFinal } },
    .moving = .{ .step = .{ .symbol = "pgzx_sm_enter", .func = ManagedWindow.enter }, .inverse = .{ .symbol = "pgzx_sm_leave", .func = ManagedWindow.leave }, .final = .{ .symbol = "pgzx_sm_total", .func = ManagedWindow.total } },
};
const both_managed = .{
    .plain = .{ .step = .{ .symbol = "pgzx_mm_step", .func = ManagedWindow.plain }, .final = .{ .symbol = "pgzx_mm_final", .func = ManagedWindow.plainFinal } },
    .moving = .{ .step = .{ .symbol = "pgzx_mm_enter", .func = ManagedWindow.enter }, .inverse = .{ .symbol = "pgzx_mm_leave", .func = ManagedWindow.leave }, .final = .{ .symbol = "pgzx_mm_total", .func = ManagedWindow.total } },
};
const managed_sql = .{
    .plain = .{ .step = .{ .symbol = "pgzx_ms_step", .func = ManagedWindow.plain }, .final = .{ .symbol = "pgzx_ms_final", .func = ManagedWindow.plainFinal } },
    .moving = .{ .step = .{ .symbol = "pgzx_ms_enter", .func = enter }, .inverse = .{ .symbol = "pgzx_ms_leave", .func = remove }, .final = .{ .symbol = "pgzx_ms_total", .func = narrowTotal } },
};
const managed_declarations = blk: {
    var text: []const u8 = "";
    for (.{ "sm", "mm", "ms" }) |kind| {
        const plain_internal = !std.mem.eql(u8, kind, "sm");
        const moving_internal = !std.mem.eql(u8, kind, "ms");
        const p = "pg_temp.pgzx_" ++ kind;
        const symbol = "pgzx_" ++ kind;
        const P = if (plain_internal) "internal" else "bigint";
        const M = if (moving_internal) "internal" else "integer";
        const strict = if (moving_internal) "" else " STRICT";
        text = text ++ "CREATE FUNCTION " ++ p ++ "_step(" ++ P ++ ",integer) RETURNS " ++ P ++ " AS '$libdir/pgzx_unit','" ++ symbol ++ "_step' LANGUAGE C;" ++
            "CREATE FUNCTION " ++ p ++ "_final(" ++ P ++ ") RETURNS bigint AS '$libdir/pgzx_unit','" ++ symbol ++ "_final' LANGUAGE C;" ++
            "CREATE FUNCTION " ++ p ++ "_enter(" ++ M ++ ",integer) RETURNS " ++ M ++ " AS '$libdir/pgzx_unit','" ++ symbol ++ "_enter' LANGUAGE C" ++ strict ++ ";" ++
            "CREATE FUNCTION " ++ p ++ "_leave(" ++ M ++ ",integer) RETURNS " ++ M ++ " AS '$libdir/pgzx_unit','" ++ symbol ++ "_leave' LANGUAGE C" ++ strict ++ ";" ++
            "CREATE FUNCTION " ++ p ++ "_total(" ++ M ++ ") RETURNS bigint AS '$libdir/pgzx_unit','" ++ symbol ++ "_total' LANGUAGE C;" ++
            "CREATE AGGREGATE " ++ p ++ "(integer) (SFUNC=" ++ p ++ "_step,STYPE=" ++ P ++ ",FINALFUNC=" ++ p ++ "_final,MSFUNC=" ++ p ++ "_enter,MINVFUNC=" ++ p ++ "_leave,MSTYPE=" ++ M ++ ",MFINALFUNC=" ++ p ++ "_total);";
    }
    break :blk text ++ "";
};
pub fn testMovingManagedAndMixedStates() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(managed_declarations, .{});
    reset(true);
    inline for (.{ "ROWS BETWEEN 2 PRECEDING AND CURRENT ROW", "ROWS UNBOUNDED PRECEDING", "ROWS BETWEEN 1 PRECEDING AND 1 PRECEDING", "RANGE BETWEEN 1 PRECEDING AND CURRENT ROW", "GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW" }) |frame| {
        var rows = try s.query("WITH v AS (SELECT p,i,i/2 k,CASE WHEN i%5<2 THEN NULL ELSE (i%7)::integer END x FROM generate_series(1,3) p CROSS JOIN generate_series(1,40) i)," ++
            "w AS (SELECT pg_temp.pgzx_sm(x) OVER w a,pg_temp.pgzx_mm(x) OVER w b,pg_temp.pgzx_ms(x) OVER w c,sum(x) OVER w expected FROM v WINDOW w AS (PARTITION BY p ORDER BY k " ++ frame ++ ")) " ++
            "SELECT count(*) FROM w WHERE a IS DISTINCT FROM expected OR b IS DISTINCT FROM expected OR c IS DISTINCT FROM expected", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(0, try rows.get(i64, 1));
    }
    inline for (.{ "", " OVER ()", " FILTER (WHERE false) OVER ()" }) |window| {
        var rows = try s.query("SELECT pg_temp.pgzx_sm(x)" ++ window ++ " IS NOT DISTINCT FROM sum(x)" ++ window ++
            " AND pg_temp.pgzx_mm(x)" ++ window ++ " IS NOT DISTINCT FROM sum(x)" ++ window ++
            " AND pg_temp.pgzx_ms(x)" ++ window ++ " IS NOT DISTINCT FROM sum(x)" ++ window ++
            " FROM (VALUES (NULL::integer),(0),(2),(NULL),(5)) v(x)", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expect(try rows.get(bool, 1));
    }
}

const BufferWindow = struct {
    const Item = struct { next: ?*Item = null, x: ?i32, bytes: []u8 };
    const State = struct { first: ?*Item = null, last: ?*Item = null, n: i64 = 0, count: usize = 0 };
    const Managed = sql.AggregateState(State);
    var restarts: usize = 0;
    var calls: usize = 0;
    var null_role: i32 = 0;
    fn setNull(role: i32) void {
        null_role = role;
    }
    fn enter(s: *Managed, x: ?i32, fcinfo: pg.FunctionCallInfo) !void {
        try std.testing.expect(fcinfo != null);
        try fail(1);
        calls += 1;
        if (null_role == 1) {
            s.value = null;
            return;
        }
        if (s.value == null) s.value = .{};
        const a = s.allocator();
        const item = try a.create(Item);
        const bytes = try a.alloc(u8, 8192);
        @memset(bytes, @as(u8, @intCast(x orelse 0)));
        item.* = .{ .x = x, .bytes = bytes };
        if (s.value.?.last) |last| last.next = item else s.value.?.first = item;
        s.value.?.last = item;
        if (x) |n| {
            s.value.?.n += n;
            s.value.?.count += 1;
        }
        // Fixed-width tests retain at most four rows, not their entire history.
        try std.testing.expect(pg.MemoryContextMemAllocated(s.memory.ctx, true) < 524288);
    }
    fn leave(_: pg.FunctionCallInfo, s: *Managed, x: ?i32) !sql.Inverse(void) {
        fail(2) catch |e| {
            if (fault_mode == 4 and e == error.PGErrorStack) return .restart;
            return e;
        };
        if (null_role == 2) {
            s.value = null;
            return .applied;
        }
        const item = s.value.?.first.?;
        try std.testing.expectEqual(x, item.x);
        for (item.bytes) |byte| try std.testing.expectEqual(@as(u8, @intCast(x orelse 0)), byte);
        if (x == 2) {
            restarts += 1;
            return .restart;
        }
        s.value.?.first = item.next;
        if (item.next == null) s.value.?.last = null;
        if (x) |n| {
            s.value.?.n -= n;
            s.value.?.count -= 1;
        }
        s.allocator().free(item.bytes);
        s.allocator().destroy(item);
        return .applied;
    }
    fn final(s: ?*const State, _: pg.FunctionCallInfo) !?i64 {
        fail(3) catch |e| {
            if (fault_mode == 4 and e == error.PGErrorStack) return null;
            return e;
        };
        const v = s orelse return null;
        return if (v.count == 0) null else v.n;
    }
};
const buffer_parts = .{
    .plain = .{ .step = .{ .symbol = "pgzx_buf_step", .func = sumNullable }, .final = .{ .symbol = "pgzx_buf_result", .func = sumFinal } },
    .moving = .{ .step = .{ .symbol = "pgzx_buf_enter", .func = BufferWindow.enter }, .inverse = .{ .symbol = "pgzx_buf_leave", .func = BufferWindow.leave }, .final = .{ .symbol = "pgzx_buf_final", .func = BufferWindow.final } },
};
const buffer_declarations =
    \\CREATE FUNCTION pg_temp.pgzx_buf_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_buf_step' LANGUAGE C;
    \\CREATE FUNCTION pg_temp.pgzx_buf_result(bigint) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_buf_result' LANGUAGE C;
    \\CREATE FUNCTION pg_temp.pgzx_buf_enter(internal,integer) RETURNS internal AS '$libdir/pgzx_unit','pgzx_buf_enter' LANGUAGE C;
    \\CREATE FUNCTION pg_temp.pgzx_buf_leave(internal,integer) RETURNS internal AS '$libdir/pgzx_unit','pgzx_buf_leave' LANGUAGE C;
    \\CREATE FUNCTION pg_temp.pgzx_buf_final(internal) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_buf_final' LANGUAGE C;
    \\CREATE AGGREGATE pg_temp.pgzx_buf(integer) (SFUNC=pg_temp.pgzx_buf_step,STYPE=bigint,FINALFUNC=pg_temp.pgzx_buf_result,MSFUNC=pg_temp.pgzx_buf_enter,MINVFUNC=pg_temp.pgzx_buf_leave,MSTYPE=internal,MFINALFUNC=pg_temp.pgzx_buf_final);
;
pub fn testMovingManagedBufferResetRestartAndEarlyStop() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(buffer_declarations, .{});
    BufferWindow.restarts = 0;
    BufferWindow.calls = 0;
    for (0..3) |_| {
        // Partition 1 never restarts: its full 3000-row history must stay bounded.
        // Partitions 2/3 retain periodic restart/replay coverage in the same query.
        var rows = try s.query(
            \\WITH v AS (SELECT p,i,CASE WHEN i%5=0 THEN NULL WHEN p=1 THEN (i%7+3)::integer ELSE (i%7)::integer END x FROM generate_series(1,3) p CROSS JOIN generate_series(1,3000) i),
            \\w AS (SELECT p,i,pg_temp.pgzx_buf(x) OVER w got,sum(x) OVER w expected FROM v WINDOW w AS (PARTITION BY p ORDER BY i ROWS BETWEEN 3 PRECEDING AND CURRENT ROW))
            \\SELECT count(*) FROM w WHERE got IS DISTINCT FROM expected
        , .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(0, try rows.get(i64, 1));
        _ = try pgzx.spi.exec("SELECT pg_temp.pgzx_buf(i%7) OVER (ORDER BY i ROWS BETWEEN 3 PRECEDING AND CURRENT ROW) FROM generate_series(1,3000) i LIMIT 5", .{});
    }
    try std.testing.expect(BufferWindow.restarts > 100);
    try std.testing.expect(BufferWindow.calls > 27000);
}

pub fn testMovingManagedNativeOwnershipAndContextGuards() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_native_enter(internal,integer) RETURNS internal AS '$libdir/pgzx_unit','pgzx_mm_enter' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_native_leave(internal,integer) RETURNS internal AS '$libdir/pgzx_unit','pgzx_mm_leave' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_native_total(internal) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_mm_total' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_native_foreign(internal,integer) RETURNS internal AS '$libdir/pgzx_unit','pgzx_buf_leave' LANGUAGE C;
    , .{});
    var infos: [4]pg.FmgrInfo = undefined;
    inline for (.{ "pgzx_native_enter(internal,integer)", "pgzx_native_leave(internal,integer)", "pgzx_native_total(internal)", "pgzx_native_foreign(internal,integer)" }, 0..) |name, i| {
        var rows = try s.query("SELECT 'pg_temp." ++ name ++ "'::regprocedure::oid", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try pgzx.err.wrap(pg.fmgr_info, .{ (try rows.get(sql.Oid, 1)).value, &infos[i] });
    }
    const S = moving.signature(both_managed).moving;
    const B = moving.signature(buffer_parts).moving;
    var storage: [@sizeOf(pg.FunctionCallInfoBaseData) + 2 * @sizeOf(pg.NullableDatum)]u8 align(@alignOf(pg.FunctionCallInfoBaseData)) = @splat(0);
    const call: pg.FunctionCallInfo = @ptrCast(&storage);
    call.*.flinfo = &infos[0];
    call.*.nargs = 2;
    call.*.args()[0] = .{ .value = 0, .isnull = true };
    call.*.args()[1] = try pgzx.datum.toNullableDatum(@as(i32, 3));
    try std.testing.expectError(error.SqlAggregateContext, managed_boundary.invokeWithContext(ManagedWindow.enter, S, .step, call, .window));
    var agg = pg.Node{ .type = pg.T_AggState };
    call.*.context = &agg;
    try std.testing.expectError(error.SqlAggregateContext, managed_boundary.invokeWithContext(ManagedWindow.enter, S, .step, call, .window));
    var window: pg.WindowAggState = std.mem.zeroes(pg.WindowAggState);
    window.ss.ps.type = pg.T_WindowAggState;
    call.*.context = @ptrCast(&window);
    try std.testing.expectError(error.SqlAggregateContext, managed_boundary.invokeWithContext(ManagedWindow.enter, S, .step, call, .window));
    var group = try pgzx.mem.createAllocSetContext("moving owner test", .{ .parent = pg.CurrentMemoryContext });
    defer group.deinit();
    var other = try pgzx.mem.createAllocSetContext("moving foreign owner", .{ .parent = pg.CurrentMemoryContext });
    defer other.deinit();
    window.curaggcontext = group.ctx;
    const owned = try managed_boundary.invokeWithContext(ManagedWindow.enter, S, .step, call, .window);
    call.*.args()[0] = owned;
    window.curaggcontext = other.ctx;
    try std.testing.expectError(error.SqlTypeMismatch, managed_boundary.invokeWithContext(ManagedWindow.enter, S, .step, call, .window));
    call.*.flinfo = &infos[1];
    try std.testing.expectError(error.SqlTypeMismatch, managed_boundary.invokeWithContext(ManagedWindow.leave, S, .inverse, call, .window));
    window.curaggcontext = group.ctx;
    call.*.flinfo = &infos[3];
    // Same native ABI, different exact Zig type: reject before invoking leave.
    try std.testing.expectError(error.SqlTypeMismatch, managed_boundary.invokeWithContext(BufferWindow.leave, B, .inverse, call, .window));
    call.*.flinfo = &infos[1];
    call.*.args()[0] = .{ .value = 1, .isnull = false };
    try std.testing.expectError(error.SqlTypeMismatch, managed_boundary.invokeWithContext(ManagedWindow.leave, S, .inverse, call, .window));
    call.*.args()[0] = .{ .value = 0, .isnull = true };
    try std.testing.expectError(error.UnexpectedNullValue, managed_boundary.invokeWithContext(ManagedWindow.leave, S, .inverse, call, .window));
    call.*.flinfo = &infos[2];
    call.*.nargs = 1;
    call.*.args()[0] = owned;
    // A final needs only the tag, not a mutable executor context or layout.
    var tag = pg.Node{ .type = pg.T_WindowAggState };
    call.*.context = &tag;
    try std.testing.expectEqual(3, try pgzx.datum.fromNullableDatum(i64, try managed_boundary.invokeWithContext(ManagedWindow.total, S, .final, call, .window)));
    group.reset();
    try std.testing.expectError(error.SqlTypeMismatch, managed_boundary.invokeWithContext(ManagedWindow.total, S, .final, call, .window));
}

// Metadata must not instantiate any callback bodies, including inverse.
const Metadata = struct {
    fn step(_: ?i32, _: i32) !i32 {
        @compileError("moving metadata analyzed step");
    }
    fn final(_: ?i32) !?i32 {
        @compileError("moving metadata analyzed final");
    }
    fn inverse(_: i32, _: i32) !sql.Inverse(i32) {
        @compileError("moving metadata analyzed inverse");
    }
};
comptime {
    const S = moving.signature(.{
        .plain = .{ .step = .{ .symbol = "meta_s", .func = Metadata.step }, .final = .{ .symbol = "meta_f", .func = Metadata.final } },
        .moving = .{ .step = .{ .symbol = "meta_ms", .func = Metadata.step }, .inverse = .{ .symbol = "meta_mi", .func = Metadata.inverse }, .final = .{ .symbol = "meta_mf", .func = Metadata.final } },
    });
    if (S.inputs.len != 1 or S.plain.state.oid != pg.INT4OID or S.moving.inverse.result.oid != pg.INT4OID or
        !S.moving.inverse.result.nullable or !@hasDecl(S.moving, "final")) @compileError("incorrect moving native metadata");
    const Bare = moving.signature(parts);
    if (@hasDecl(Bare.moving, "final")) @compileError("absent moving final must be omitted");
    const ManagedMeta = struct {
        fn step(_: *ManagedWindow.Managed, _: i32, _: pg.FunctionCallInfo) !void {
            @compileError("managed moving step body reflected");
        }
        fn inverse(_: pg.FunctionCallInfo, _: *ManagedWindow.Managed, _: ?i32) !sql.Inverse(void) {
            @compileError("managed moving inverse body reflected");
        }
        fn final(_: ?*const ManagedWindow.Total, _: pg.FunctionCallInfo) !?i64 {
            @compileError("managed moving final body reflected");
        }
    };
    const MS = moving.signature(.{
        .plain = .{ .step = .{ .symbol = "meta_ps", .func = ManagedMeta.step }, .final = .{ .symbol = "meta_pf", .func = ManagedMeta.final } },
        .moving = .{ .step = .{ .symbol = "meta_ws", .func = ManagedMeta.step }, .inverse = .{ .symbol = "meta_wi", .func = ManagedMeta.inverse }, .final = .{ .symbol = "meta_wf", .func = ManagedMeta.final } },
    });
    if (MS.inputs.len != 1 or MS.plain.state != .internal or MS.moving.state != .internal or MS.moving.inverse.result != .internal or
        MS.moving.final.result.sql.oid != pg.INT8OID or MS.moving.step.inputs.len != 2 or MS.moving.step.inputs[1].sql.nullable or
        MS.moving.inverse.strict or !MS.moving.inverse.inputs[1].sql.nullable)
        @compileError("incorrect managed moving metadata");
    sql.movingAggregate(buffer_parts);
    sql.function("pgzx_buf_null", BufferWindow.setNull);
    sql.movingAggregate(sql_managed);
    sql.movingAggregate(both_managed);
    sql.movingAggregate(managed_sql);
    sql.movingAggregate(parts);
    sql.movingAggregate(nullable_parts);
    sql.movingAggregate(wide_parts);
    sql.movingAggregate(text_parts);
    sql.movingAggregate(error_parts);
    sql.function("pgzx_win_reset", reset);
    sql.function("pgzx_win_count", count);
    sql.function("pgzx_win_fault", fault);
    sql.function("pgzx_win_cleaned", wasCleaned);
}
