const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const pg = pgzx.pg;

var factories: i32 = 0;
var calls: i32 = 0;
var cleanups: i32 = 0;
var growth: usize = 0;

const Series = struct {
    left: i32,
    pub fn next(self: *Series) sql.StreamStep(?i32) {
        calls += 1;
        if (self.left <= 0) return .done;
        self.left -= 1;
        return .{ .row = if (self.left == 1) null else self.left };
    }
    pub fn deinit(_: *Series) void {
        cleanups += 1;
    }
};
fn series(n: i32) Series {
    factories += 1;
    return .{ .left = n };
}
fn reset() void {
    factories = 0;
    calls = 0;
    cleanups = 0;
    growth = 0;
}
fn counts() ![]const u8 {
    return std.fmt.allocPrint(pgzx.mem.PGCurrentContextAllocator, "{d}/{d}/{d}", .{ factories, calls, cleanups });
}
fn memoryGrowth() i64 {
    return @intCast(growth);
}

const Wide = struct {
    // Stronger than i128's natural alignment: the frame must not assume 16.
    remaining: i128 align(64) = 2,

    fn make() Wide {
        return .{};
    }
    pub fn next(self: *Wide) sql.StreamStep(i32) {
        if (self.remaining == 0) return .done;
        self.remaining -= 1;
        return .{ .row = @intCast(self.remaining) };
    }
    pub fn deinit(_: *Wide) void {
        cleanups += 1;
    }
};

pub fn testStreamOveralignedState() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_stream_wide() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_wide' LANGUAGE C", .{});
    reset();
    {
        var rows = try s.queryTyped(bool, "SELECT array_agg(v) IS NOT DISTINCT FROM ARRAY[1,0] FROM pg_temp.pgzx_stream_wide() v", .{});
        defer rows.deinit();
        try std.testing.expect(try rows.next() orelse false);
    }
    try std.testing.expectEqual(1, cleanups);
    _ = try pgzx.spi.exec("SELECT pg_temp.pgzx_stream_wide() LIMIT 1", .{});
    try std.testing.expectEqual(2, cleanups);
}

const Repeat = struct {
    value: []const u8,
    left: i32,
    multi: pg.MemoryContext,
    requests: usize = 0,
    baseline: usize = 0,
    pub fn next(self: *Repeat) !sql.StreamStep([]const u8) {
        calls += 1;
        try std.testing.expect(pg.CurrentMemoryContext != self.multi);
        const used = pg.MemoryContextMemAllocated(self.multi, true);
        // The first returned row may trigger lazy backend setup. Measure from
        // the second request, before next or encoding can allocate this row.
        if (self.requests == 1) self.baseline = used;
        if (self.requests >= 1) {
            growth = @max(growth, used -| self.baseline);
            try std.testing.expect(used <= self.baseline + 65536);
        }
        self.requests += 1;
        if (self.left <= 0) return .done;
        self.left -= 1;
        return .{ .row = self.value };
    }
    pub fn deinit(self: *Repeat) void {
        // State and copied inputs are still live during the reset callback.
        std.debug.assert(self.value.len == 0 or self.value[0] == 'x');
        cleanups += 1;
    }
};
fn repeat(value: []const u8, n: i32, fcinfo: pg.FunctionCallInfo) Repeat {
    std.debug.assert(fcinfo != null);
    factories += 1;
    return .{ .value = value, .left = n, .multi = pg.CurrentMemoryContext };
}

const Failing = struct {
    mode: i32,
    first: bool = true,
    pub fn next(self: *Failing) !sql.StreamStep([]const u8) {
        calls += 1;
        if (self.first) {
            self.first = false;
            return .{ .row = "before error" };
        }
        switch (self.mode) {
            0 => return error.StreamCallbackFailed,
            1 => _ = try sql.Numeric.parse("invalid stream numeric"),
            2 => return .{ .row = "invalid\x00text" },
            3 => {
                _ = try pgzx.spi.connect();
                defer pgzx.spi.finish();
                _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
            },
            4 => _ = sql.Numeric.parse("invalid stream numeric") catch return .done,
            5 => _ = sql.Numeric.parse("invalid stream numeric") catch return error.StreamCallbackFailed,
            else => {},
        }
        return .done;
    }
    pub fn deinit(_: *Failing) void {
        cleanups += 1;
    }
};
fn failing(mode: i32) !Failing {
    factories += 1;
    if (mode == 6) _ = sql.Numeric.parse("invalid stream numeric") catch return .{ .mode = mode };
    if (mode == 7) _ = sql.Numeric.parse("invalid stream numeric") catch return error.StreamFactoryFailed;
    return .{ .mode = mode };
}
fn factoryFailure() !Series {
    factories += 1;
    return error.StreamFactoryFailed;
}

const Borrowed = struct {
    pub fn next(_: *Borrowed) !sql.StreamStep(sql.Jsonb) {
        calls += 1;
        var stale: sql.Jsonb = undefined;
        {
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var rows = try s.query("SELECT '{\"x\":1}'::jsonb", .{});
            defer rows.deinit();
            if (!rows.next()) return error.MissingRow;
            stale = try rows.getBorrowed(sql.Jsonb, 1);
        }
        return .{ .row = stale };
    }
    pub fn deinit(_: *Borrowed) void {
        cleanups += 1;
    }
};
fn borrowed() Borrowed {
    factories += 1;
    return .{};
}
fn guard() Series {
    factories += 1;
    return .{ .left = 0 };
}
fn nullable(n: ?i32) Series {
    return series(n orelse 0);
}

pub fn testStreamLazyLifecycleNullAndInstances() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_stream_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_series' LANGUAGE C", .{});
    reset();
    _ = try pgzx.spi.exec("SELECT pg_temp.pgzx_stream_series(100000) LIMIT 1", .{});
    try std.testing.expectEqual(@as(i32, 1), factories);
    try std.testing.expectEqual(@as(i32, 1), calls);
    try std.testing.expectEqual(@as(i32, 1), cleanups);
    reset();
    {
        var rows = try s.query("SELECT array_agg(v) IS NOT DISTINCT FROM ARRAY[2,NULL,0] FROM pg_temp.pgzx_stream_series(3) v", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expect(try rows.get(bool, 1));
    }
    try std.testing.expectEqual(@as(i32, 1), factories);
    try std.testing.expectEqual(@as(i32, 4), calls);
    try std.testing.expectEqual(@as(i32, 1), cleanups);
    reset();
    _ = try pgzx.spi.exec("SELECT pg_temp.pgzx_stream_series(0)", .{});
    try std.testing.expectEqual(@as(i32, 1), factories);
    try std.testing.expectEqual(@as(i32, 1), calls);
    try std.testing.expectEqual(@as(i32, 1), cleanups);
    reset();
    {
        var rows = try s.query("SELECT pg_temp.pgzx_stream_series(1), pg_temp.pgzx_stream_series(3)", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(0, try rows.get(i32, 1));
        try std.testing.expectEqual(2, try rows.get(i32, 2));
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(@as(?i32, null), try rows.get(?i32, 1));
        try std.testing.expectEqual(@as(?i32, null), try rows.get(?i32, 2));
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(@as(?i32, null), try rows.get(?i32, 1));
        try std.testing.expectEqual(0, try rows.get(i32, 2));
        try std.testing.expect(!rows.next());
    }
    try std.testing.expectEqual(@as(i32, 2), factories);
    try std.testing.expectEqual(@as(i32, 6), calls);
    try std.testing.expectEqual(@as(i32, 2), cleanups);
    reset();
    _ = try pgzx.spi.exec("SELECT n, pg_temp.pgzx_stream_series(n) FROM (VALUES (0),(1),(2)) s(n)", .{});
    try std.testing.expectEqual(@as(i32, 3), factories);
    try std.testing.expectEqual(@as(i32, 6), calls);
    try std.testing.expectEqual(@as(i32, 3), cleanups);
}

const scalar_cases = .{
    .{ sql.Bytea, "bytea", "decode(repeat('00ff',16384),'hex')" },
    .{ sql.Jsonb, "jsonb", "jsonb_build_object('k',repeat('x',65536))" },
    .{ sql.Numeric, "numeric", "9007199254740993.0100::numeric" },
    .{ sql.Array([]const u8), "text[]", "ARRAY['first',NULL,repeat('x',65536)]" },
};

fn Echo(comptime T: type) type {
    return struct {
        value: ?T,
        left: u8 = 2,
        pub fn next(self: *@This()) sql.StreamStep(?T) {
            calls += 1;
            if (self.left == 0) return .done;
            self.left -= 1;
            return .{ .row = self.value };
        }
        fn factory(value: ?T) @This() {
            factories += 1;
            return .{ .value = value };
        }
        // No deinit: memory-only states do not require a cleanup hook.
    };
}

pub fn testStreamOwnedScalarReferencesAndOptionalDeinit() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    inline for (scalar_cases, 0..) |e, i| {
        const name = "pgzx_stream_echo_" ++ std.fmt.comptimePrint("{d}", .{i});
        _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp." ++ name ++ "(" ++ e[1] ++ ") RETURNS SETOF " ++ e[1] ++
            " AS '$libdir/pgzx_unit','" ++ name ++ "' LANGUAGE C", .{});
        reset();
        var rows = try s.query("SELECT (SELECT count(*) FROM (SELECT pg_temp." ++ name ++ "(" ++ e[2] ++ ") v) t WHERE v IS NOT DISTINCT FROM " ++ e[2] ++ "), " ++
            "(SELECT count(*) FROM pg_temp." ++ name ++ "(NULL) v WHERE v IS NULL)", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(2, try rows.get(i64, 1));
        try std.testing.expectEqual(2, try rows.get(i64, 2));
        try std.testing.expectEqual(@as(i32, 2), factories);
        try std.testing.expectEqual(@as(i32, 6), calls);
        try std.testing.expectEqual(@as(i32, 0), cleanups);
    }
}

pub fn testStreamNativeContextGuardsBeforeFactory() !void {
    const boundary = @import("../pgzx/sql/stream.zig");
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(guard, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(guard, &call));
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_stream_guard() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_stream_guard' LANGUAGE C", .{});
    var rows = try s.query("SELECT 'pg_temp.pgzx_stream_guard()'::regprocedure::oid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    var info: pg.FmgrInfo = undefined;
    try pgzx.err.wrap(pg.fmgr_info, .{ (try rows.get(sql.Oid, 1)).value, &info });
    call.flinfo = &info;
    reset();
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    var wrong = pg.Node{ .type = pg.T_TriggerData };
    call.resultinfo = &wrong;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    var result: pg.ReturnSetInfo = std.mem.zeroes(pg.ReturnSetInfo);
    result.type = pg.T_ReturnSetInfo;
    call.resultinfo = @ptrCast(&result);
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    var context: pg.ExprContext = std.mem.zeroes(pg.ExprContext);
    result.econtext = &context;
    result.allowedModes = pg.SFRM_ValuePerCall;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    context.type = pg.T_ExprContext;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    context.ecxt_per_query_memory = pg.CurrentMemoryContext;
    result.allowedModes = pg.SFRM_Materialize;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    result.allowedModes = 0;
    try std.testing.expectError(error.SqlSetContext, boundary.invoke(guard, &call));
    result.allowedModes = pg.SFRM_ValuePerCall;
    info.fn_retset = false;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(guard, &call));
    info.fn_retset = true;
    const desc = try pgzx.err.wrap(pg.CreateTemplateTupleDesc, .{@as(c_int, 1)});
    defer pg.FreeTupleDesc(desc);
    result.expectedDesc = desc;
    try pgzx.err.wrap(pg.TupleDescInitEntry, .{ desc, @as(pg.AttrNumber, 1), "value", @as(pg.Oid, pg.TEXTOID), @as(i32, -1), @as(c_int, 0) });
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(guard, &call));
    try pgzx.err.wrap(pg.TupleDescInitEntry, .{ desc, @as(pg.AttrNumber, 1), "value", @as(pg.Oid, pg.INT4OID), @as(i32, 0), @as(c_int, 0) });
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(guard, &call));
    try std.testing.expectEqual(@as(i32, 0), factories);
    try std.testing.expectEqual(@as(i32, 0), calls);
    try std.testing.expectEqual(@as(i32, 0), cleanups);
    try std.testing.expect(info.fn_extra == null);
}

pub fn testStreamMetadataDoesNotAnalyzeBodies() !void {
    const BodyFree = struct {
        pub fn next(_: *@This()) anyerror!sql.StreamStep(i32) {
            @compileError("next body analyzed");
        }
        pub fn deinit(_: *@This()) void {
            @compileError("deinit body analyzed");
        }
        fn factory(_: ?[]const u8, _: pg.FunctionCallInfo) anyerror!@This() {
            @compileError("factory body analyzed");
        }
    };
    const S = @import("../pgzx/sql/stream.zig").signature(BodyFree.factory);
    try std.testing.expect(S.State == BodyFree and S.Row == i32);
    try std.testing.expect(S.inputs.len == 1 and S.allows_null_input);
    try std.testing.expect(S.outputs.len == 1 and S.column_names == null);
}

const Row = struct { n: i32, label: ?[]const u8 };
const One = struct { n: ?i32 };
const Pair = sql.Composite(.{ .schema = "a", .name = "pair" }, struct { n: ?i32, t: ?[]const u8 });
const Wrapped = struct { p: ?Pair };
const Nested = struct { p: ?Pair, texts: ?sql.Array([]const u8) };
const Box = sql.Composite(.{ .schema = "a", .name = "stream_box" }, Wrapped);

const Table = struct {
    left: i32,
    pub fn next(self: *Table) sql.StreamStep(Row) {
        calls += 1;
        if (self.left <= 0) return .done;
        self.left -= 1;
        return .{ .row = .{ .n = self.left, .label = if (self.left == 1) "first" else null } };
    }
};
fn table(n: i32) Table {
    factories += 1;
    return .{ .left = n };
}
fn Rows(comptime T: type) type {
    return struct {
        value: T,
        left: u8 = 2,
        pub fn next(self: *@This()) sql.StreamStep(T) {
            calls += 1;
            if (self.left == 0) return .done;
            self.left -= 1;
            return .{ .row = self.value };
        }
    };
}
fn one(n: ?i32) Rows(One) {
    factories += 1;
    return .{ .value = .{ .n = n } };
}
fn wrapped(p: ?Pair) Rows(Wrapped) {
    factories += 1;
    return .{ .value = .{ .p = p } };
}
fn nested(p: ?Pair, texts: ?sql.Array([]const u8)) Rows(Nested) {
    factories += 1;
    return .{ .value = .{ .p = p, .texts = texts } };
}
const disposable = @import("fmgr.zig").requireDisposable;
fn changeLayout(mode: i32) !void {
    try disposable();
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(if (mode == 0)
        "ALTER TYPE a.pair RENAME TO old_stream_pair; CREATE TYPE a.pair AS (n integer,t text); ALTER TYPE a.stream_box ALTER ATTRIBUTE p TYPE a.pair"
    else
        "ALTER TYPE a.pair RENAME ATTRIBUTE t TO label", .{});
}
const Changed = struct {
    mode: i32,
    pub fn next(self: *Changed) !sql.StreamStep(?Box) {
        calls += 1;
        try changeLayout(self.mode);
        return .{ .row = null };
    }
};
fn changed(mode: i32) Changed {
    factories += 1;
    return .{ .mode = mode };
}
fn changedFactory(mode: i32) !Changed {
    factories += 1;
    try changeLayout(mode);
    return .{ .mode = mode };
}
fn changePositionalLayout() !void {
    try disposable();
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("ALTER TYPE a.stream_positional ALTER ATTRIBUTE t TYPE varchar(2)", .{});
}
const Positional = struct {
    change: bool,
    ready: bool = true,
    pub fn next(self: *Positional) !sql.StreamStep(struct { n: i32, t: []const u8 }) {
        calls += 1;
        if (!self.ready) return .done;
        self.ready = false;
        if (self.change) try changePositionalLayout();
        return .{ .row = .{ .n = 1, .t = "example" } };
    }
};
fn positional(in_factory: bool) !Positional {
    factories += 1;
    if (in_factory) try changePositionalLayout();
    return .{ .change = !in_factory };
}
// Change an earlier column only after its value has been encoded.
const LateCodec = struct {
    pub const Value = enum { unchanged, narrow, replace };
    pub const storage: sql.StorageLayout = .{ .length = null, .alignment = .int };
    pub fn encode(change: Value) ![]const u8 {
        if (change != .unchanged) {
            try disposable();
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec(if (change == .narrow)
                "ALTER TYPE a.stream_encoded ALTER ATTRIBUTE t TYPE varchar(2)"
            else
                "ALTER TYPE a.flag RENAME TO old_flag; CREATE TYPE a.flag AS ENUM ('ok'); ALTER TYPE a.inner_pair ALTER ATTRIBUTE e TYPE a.flag", .{});
        }
        return "ok";
    }
    pub fn decode(_: []const u8) !Value {
        return .unchanged;
    }
};
const LateBytes = sql.Custom(.{ .schema = "pg_catalog", .name = "bytea" }, LateCodec);
const Encoded = struct { t: []const u8, b: LateBytes };
const NamedEncoded = sql.Composite(.{ .schema = "a", .name = "stream_encoded" }, Encoded);
fn encoded(change: bool) Rows(Encoded) {
    return .{ .value = .{ .t = "example", .b = .{ .value = if (change) .narrow else .unchanged } }, .left = 1 };
}
const Flag = sql.Enum(.{ .schema = "a", .name = "flag" }, enum { ok });
const Inner = sql.Composite(.{ .schema = "a", .name = "inner_pair" }, struct { e: Flag, b: LateBytes });
const Outer = struct { i: Inner, b: LateBytes };
const NamedOuter = sql.Composite(.{ .schema = "a", .name = "outer_pair" }, Outer);
fn nestedScalar(where: i32) NamedOuter {
    return .{ .value = .{
        .i = .{ .value = .{ .e = .{ .value = .ok }, .b = .{ .value = if (where == 1) .replace else .unchanged } } },
        .b = .{ .value = if (where == 2) .replace else .unchanged },
    } };
}
fn nestedEncoder(where: i32) !Rows(Outer) {
    if (where == 3) _ = try LateCodec.encode(.replace); // During factory execution, before row encoding.
    return .{ .value = nestedScalar(where).value, .left = 1 };
}
fn namedEncoded(change: bool) Rows(NamedEncoded) {
    return .{ .value = .{ .value = encoded(change).value }, .left = 1 };
}
// Exercise the same catalog changes as the stream fixtures, including changes
// after the final put and callbacks that never emit a row.
fn positionalSet(out: *sql.SetOf(struct { n: i32, t: []const u8 }), mode: i32) !void {
    if (mode == 1 or mode == 4) try changePositionalLayout();
    if (mode == 4) {
        // Validate the restored layout in a child, then abort it. The parent
        // sees varchar(2) again without a command counter increment.
        const ctx = pg.CurrentMemoryContext;
        const owner = pg.CurrentResourceOwner;
        try pgzx.err.wrap(pg.BeginInternalSubTransaction, .{null});
        defer {
            _ = pg.MemoryContextSwitchTo(ctx);
            pg.RollbackAndReleaseCurrentSubTransaction();
            pg.CurrentResourceOwner = owner;
        }
        _ = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("ALTER TYPE a.stream_positional ALTER ATTRIBUTE t TYPE text", .{});
        out.put(.{ .n = 0, .t = "ok" }) catch |e| {
            if (e == error.SqlTypeMismatch) return error.RestoredLayoutRejected;
            return e;
        };
    }
    if (mode != 3) try out.put(.{ .n = 1, .t = "example" });
    if (mode == 1 or mode == 4) return error.StaleRowAccepted;
    if (mode == 2 or mode == 3) try changePositionalLayout();
}
fn lateSet(out: *sql.SetOf(NamedEncoded)) !void {
    try out.put(namedEncoded(true).value);
    return error.StaleRowAccepted;
}
fn nestedSet(out: *sql.SetOf(Outer), mode: i32) !void {
    if (mode == 3) _ = try LateCodec.encode(.replace);
    try out.put(nestedScalar(mode).value);
    return error.StaleRowAccepted;
}

pub fn testMaterializedSetRechecksLayoutAndNestedIdentities() !void {
    disposable() catch return error.SkipZigTest;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\DO $$ DECLARE q text; BEGIN
        \\  CREATE SCHEMA a;
        \\  CREATE TYPE a.stream_positional AS (n integer,t text);
        \\  CREATE TYPE a.stream_encoded AS (t text,b bytea);
        \\  CREATE TYPE a.flag AS ENUM ('ok');
        \\  CREATE TYPE a.inner_pair AS (e a.flag,b bytea);
        \\  CREATE TYPE a.outer_pair AS (i a.inner_pair,b bytea);
        \\  CREATE FUNCTION a.pos(integer) RETURNS SETOF a.stream_positional AS '$libdir/pgzx_unit','pgzx_set_positional' LANGUAGE C;
        \\  CREATE FUNCTION a.late() RETURNS SETOF a.stream_encoded AS '$libdir/pgzx_unit','pgzx_set_late' LANGUAGE C;
        \\  CREATE FUNCTION a.nested(integer) RETURNS SETOF a.outer_pair AS '$libdir/pgzx_unit','pgzx_set_nested' LANGUAGE C;
        \\  FOREACH q IN ARRAY ARRAY['SELECT a.pos(1)', 'SELECT * FROM a.pos(2)', 'SELECT a.pos(3)', 'SELECT a.pos(4)',
        \\    'SELECT * FROM a.late()', 'SELECT a.nested(2)', 'SELECT * FROM a.nested(3)'] LOOP
        \\    BEGIN EXECUTE q; RAISE EXCEPTION 'stale materialized result accepted: %',q;
        \\    EXCEPTION WHEN datatype_mismatch THEN
        \\      IF SQLERRM IS DISTINCT FROM 'SQL conversion failed: SqlTypeMismatch' THEN RAISE; END IF;
        \\    END;
        \\  END LOOP;
        \\  IF (SELECT t FROM a.pos(0)) IS DISTINCT FROM 'example' THEN RAISE EXCEPTION 'expected ordinary row'; END IF;
        \\  RAISE EXCEPTION SQLSTATE 'PT001';
        \\EXCEPTION WHEN SQLSTATE 'PT001' THEN NULL; END $$;
    , .{});
}

const ChangedFields = struct {
    mode: i32,
    pub fn next(self: *ChangedFields) !sql.StreamStep(Wrapped) {
        calls += 1;
        try changeLayout(0);
        return .{ .row = .{ .p = if (self.mode == 0) null else .{ .origin = .borrowed, .value = undefined } } };
    }
};
fn changedFields(mode: i32) ChangedFields {
    factories += 1;
    return .{ .mode = mode };
}
const BorrowedFields = struct {
    pub fn next(_: *BorrowedFields) sql.StreamStep(Nested) {
        calls += 1;
        // A borrowed value must be rejected before its expired fields are read.
        return .{ .row = .{ .p = .{ .origin = .borrowed, .value = undefined }, .texts = null } };
    }
};
fn borrowedFields() BorrowedFields {
    factories += 1;
    return .{};
}

pub fn testStreamTableAndScalarOutPhysicalValues() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_stream_table(integer) RETURNS TABLE(n integer,label text) AS '$libdir/pgzx_unit','pgzx_stream_table' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.pgzx_stream_one(integer) RETURNS TABLE(n integer) AS '$libdir/pgzx_unit','pgzx_stream_one' LANGUAGE C", .{});
    var rows = try s.query("SELECT (SELECT array_agg(n ORDER BY n) FROM pg_temp.pgzx_stream_table(2)) IS NOT DISTINCT FROM ARRAY[0,1], " ++
        "(SELECT array_agg(label ORDER BY n) FROM pg_temp.pgzx_stream_table(2)) IS NOT DISTINCT FROM ARRAY[NULL,'first']::text[], " ++
        "(SELECT count(*) FROM (SELECT (pg_temp.pgzx_stream_table(2)).label AS label) t WHERE label='first')=1, " ++
        "(SELECT array_agg(n) FROM pg_temp.pgzx_stream_one(1)) IS NOT DISTINCT FROM ARRAY[1,1], " ++
        "(SELECT count(*) FROM (SELECT pg_temp.pgzx_stream_one(NULL) n) t WHERE n IS NOT DISTINCT FROM NULL)=2", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    inline for (1..6) |i| try std.testing.expect(try rows.get(bool, i));
}

pub fn testStreamActualDescriptorBeforePayloadAndFactory() !void {
    const boundary = @import("../pgzx/sql/stream.zig");
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_stream_cold(integer) RETURNS TABLE(n integer,label varchar(8)) AS '$libdir/pgzx_unit','pgzx_stream_table' LANGUAGE C", .{});
    var rows = try s.query("SELECT 'pg_temp.pgzx_stream_cold(integer)'::regprocedure::oid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    var info: pg.FmgrInfo = undefined;
    try pgzx.err.wrap(pg.fmgr_info, .{ (try rows.get(sql.Oid, 1)).value, &info });
    var storage: [@sizeOf(pg.FunctionCallInfoBaseData) + @sizeOf(pg.NullableDatum)]u8 align(@alignOf(pg.FunctionCallInfoBaseData)) = @splat(0);
    const call: pg.FunctionCallInfo = @ptrCast(&storage);
    call.*.flinfo = &info;
    call.*.nargs = 1;
    // Decoding this required argument would raise UnexpectedNullValue, not the
    // layout error. The caller-supplied shape deliberately matches Zig.
    call.*.args()[0] = .{ .value = 0, .isnull = true };
    var context: pg.ExprContext = std.mem.zeroes(pg.ExprContext);
    context.type = pg.T_ExprContext;
    context.ecxt_per_query_memory = pg.CurrentMemoryContext;
    var result: pg.ReturnSetInfo = std.mem.zeroes(pg.ReturnSetInfo);
    result.type = pg.T_ReturnSetInfo;
    result.econtext = &context;
    result.allowedModes = pg.SFRM_ValuePerCall;
    call.*.resultinfo = @ptrCast(&result);
    const desc = try pgzx.err.wrap(pg.CreateTemplateTupleDesc, .{@as(c_int, 2)});
    defer pg.FreeTupleDesc(desc);
    try pgzx.err.wrap(pg.TupleDescInitEntry, .{ desc, @as(pg.AttrNumber, 1), "n", @as(pg.Oid, pg.INT4OID), @as(i32, -1), @as(c_int, 0) });
    try pgzx.err.wrap(pg.TupleDescInitEntry, .{ desc, @as(pg.AttrNumber, 2), "label", @as(pg.Oid, pg.TEXTOID), @as(i32, -1), @as(c_int, 0) });
    result.expectedDesc = desc;
    reset();
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(table, call));
    try std.testing.expectEqual(@as(i32, 0), factories);
    try std.testing.expectEqual(@as(i32, 0), calls);
    try std.testing.expect(info.fn_extra == null);
}

comptime {
    sql.function("pgzx_stream_disposable", disposable);
    sql.streamFunction("pgzx_stream_table", table);
    sql.streamFunction("pgzx_stream_one", one);
    sql.streamFunction("pgzx_stream_pair", Echo(Pair).factory);
    sql.streamFunction("pgzx_stream_wrapped", wrapped);
    sql.streamFunction("pgzx_stream_nested", nested);
    sql.streamFunction("pgzx_stream_box", Echo(Box).factory);
    sql.streamFunction("pgzx_stream_changed", changed);
    sql.streamFunction("pgzx_stream_changed_factory", changedFactory);
    sql.streamFunction("pgzx_stream_changed_fields", changedFields);
    sql.setFunction("pgzx_set_positional", positionalSet);
    sql.setFunction("pgzx_set_late", lateSet);
    sql.setFunction("pgzx_set_nested", nestedSet);
    sql.streamFunction("pgzx_stream_positional", positional);
    sql.streamFunction("pgzx_stream_encoded", encoded);
    sql.streamFunction("pgzx_stream_named_encoded", namedEncoded);
    sql.streamFunction("pgzx_stream_nested_encoder", nestedEncoder);
    sql.function("pgzx_nested_scalar", nestedScalar);
    sql.streamFunction("pgzx_stream_borrowed_fields", borrowedFields);
    sql.streamFunction("pgzx_stream_series", series);
    sql.streamFunction("pgzx_stream_wide", Wide.make);
    sql.streamFunction("pgzx_stream_repeat", repeat);
    sql.streamFunction("pgzx_stream_failing", failing);
    sql.streamFunction("pgzx_stream_factory_failure", factoryFailure);
    sql.streamFunction("pgzx_stream_borrowed", borrowed);
    sql.streamFunction("pgzx_stream_guard", guard);
    sql.streamFunction("pgzx_stream_nullable", nullable);
    sql.function("pgzx_stream_reset", reset);
    sql.function("pgzx_stream_counts", counts);
    sql.function("pgzx_stream_growth", memoryGrowth);
    for (scalar_cases, 0..) |e, i| {
        sql.streamFunction("pgzx_stream_echo_" ++ std.fmt.comptimePrint("{d}", .{i}), Echo(e[0]).factory);
    }
}
