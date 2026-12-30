const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const pg = pgzx.pg;
const boundary = @import("../pgzx/sql/aggregate_state.zig");
const parallel = @import("../pgzx/sql/parallel.zig");
const codec = @import("../pgzx/sql/codec.zig");

// Exercise a state wider than PostgreSQL MAXALIGN through real groups,
// transport, recycling and reset, including on PG15.
const Total = struct { n: i128 };
const Managed = sql.AggregateState(Total);
// Snapshot before assignment: Zig result-location writes may alias s.value.
fn add(s: *Managed, x: ?i32) void {
    if (x) |v| {
        const previous = if (s.value) |a| a.n else 0;
        s.value = .{ .n = previous + v };
    }
}
fn merge(s: *Managed, r: ?*const Total) void {
    if (r) |v| {
        const previous = if (s.value) |a| a.n else 0;
        s.value = .{ .n = previous + v.n };
    }
}
fn finish(s: ?*const Total) !?i64 {
    const value = s orelse return null;
    return std.math.cast(i64, value.n) orelse error.SqlValueTooLarge;
}
// Wire format: signed decimal UTF-8, no padding, pointers or struct bytes.
fn serial(s: *const Total) ![]const u8 {
    return std.fmt.allocPrint(pgzx.mem.PGCurrentContextAllocator, "{d}", .{s.n});
}
fn deserial(bytes: []const u8) !Total {
    return .{ .n = std.fmt.parseInt(i128, bytes, 10) catch return error.InvalidCustomLength };
}
// PostgreSQL walks all descendants of the shared hash context for every
// new key. Check that work directly instead of timing a CI machine.
var hash_steps: ?usize = null;
fn observedAdd(s: *Managed, x: ?i32, fcinfo: pg.FunctionCallInfo) !void {
    if (hash_steps) |*count| {
        const agg: *pg.AggState = @ptrCast(@alignCast(fcinfo.*.context));
        if (agg.curaggcontext == agg.hashcontext) {
            count.* += 1;
            var child = agg.hashcontext.*.ecxt_per_tuple_memory.*.firstchild;
            var children: usize = 0;
            while (child != null) : (child = child.*.nextchild) {
                children += 1;
                if (children > 16) return error.PerKeyMemoryContexts;
            }
        }
    }
    add(s, x);
}
const parts = .{
    .step = .{ .symbol = "pgzx_managed_step", .func = observedAdd },
    .combine = .{ .symbol = "pgzx_managed_merge", .func = merge },
    .final = .{ .symbol = "pgzx_managed_final", .func = finish },
    .serial = .{ .symbol = "pgzx_managed_serial", .func = serial },
    .deserial = .{ .symbol = "pgzx_managed_deserial", .func = deserial },
};

const declarations =
    \\CREATE OR REPLACE FUNCTION pg_temp.pgzx_managed_step(internal,integer) RETURNS internal AS '$libdir/pgzx_unit','pgzx_managed_step' LANGUAGE C;
    \\CREATE OR REPLACE FUNCTION pg_temp.pgzx_managed_merge(internal,internal) RETURNS internal AS '$libdir/pgzx_unit','pgzx_managed_merge' LANGUAGE C;
    \\CREATE OR REPLACE FUNCTION pg_temp.pgzx_managed_final(internal) RETURNS bigint AS '$libdir/pgzx_unit','pgzx_managed_final' LANGUAGE C;
    \\CREATE OR REPLACE FUNCTION pg_temp.pgzx_managed_serial(internal) RETURNS bytea AS '$libdir/pgzx_unit','pgzx_managed_serial' LANGUAGE C STRICT;
    \\CREATE OR REPLACE FUNCTION pg_temp.pgzx_managed_deserial(bytea,internal) RETURNS internal AS '$libdir/pgzx_unit','pgzx_managed_deserial' LANGUAGE C STRICT;
;

pub fn testManagedAggregateGroupsAndNulls() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(declarations ++
        "CREATE AGGREGATE pg_temp.pgzx_managed_sum(integer) (SFUNC=pg_temp.pgzx_managed_step,STYPE=internal,SSPACE=128,COMBINEFUNC=pg_temp.pgzx_managed_merge,FINALFUNC=pg_temp.pgzx_managed_final,SERIALFUNC=pg_temp.pgzx_managed_serial,DESERIALFUNC=pg_temp.pgzx_managed_deserial,PARALLEL=SAFE)", .{});
    inline for (.{ "on", "off" }) |hashagg| {
        _ = try pgzx.spi.exec("SET LOCAL enable_hashagg=" ++ hashagg, .{});
        if (comptime std.mem.eql(u8, hashagg, "on")) {
            hash_steps = 0;
            defer hash_steps = null;
            var groups = try s.query(
                "SELECT count(*) FROM (SELECT i%2048 AS k, pg_temp.pgzx_managed_sum(1) AS n " ++
                    "FROM generate_series(1,4096) i GROUP BY 1) g WHERE n = 2",
                .{},
            );
            defer groups.deinit();
            try std.testing.expect(groups.next());
            try std.testing.expectEqual(2048, try groups.get(i64, 1));
            try std.testing.expectEqual(4096, hash_steps.?);
        }
        var rows = try s.query(
            "SELECT count(*) FROM (SELECT g,pg_temp.pgzx_managed_sum(x) got,sum(x) expected " ++
                "FROM (VALUES (1,1),(1,NULL),(1,4),(2,NULL),(2,NULL),(3,-7),(3,2)) v(g,x) " ++
                "GROUP BY GROUPING SETS ((g),())) checks WHERE got IS DISTINCT FROM expected",
            .{},
        );
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(0, try rows.get(i64, 1));
    }
    var empty = try s.query("SELECT pg_temp.pgzx_managed_sum(x) FROM (SELECT 1 x WHERE false) v", .{});
    defer empty.deinit();
    try std.testing.expect(empty.next());
    try std.testing.expectEqual(@as(?i64, null), try empty.get(?i64, 1));
}

const Signature = parallel.signature(parts);
const nil = pg.NullableDatum{ .value = 0, .isnull = true };
const dummy = pg.NullableDatum{ .value = 0, .isnull = false };

fn loadInfo(comptime name: []const u8, target: *pg.FmgrInfo) !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT 'pg_temp." ++ name ++ "'::regprocedure::oid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try pgzx.err.wrap(pg.fmgr_info, .{ (try rows.get(sql.Oid, 1)).value, target });
}

fn clear(s: *Managed, x: ?i32) !void {
    if (x == null) {
        s.value = null;
        // Even allocations made by a callback that leaves NULL must be freed.
        _ = try s.allocator().alloc(u8, 8192);
    } else add(s, x);
}
fn churn(s: *Managed, x: ?i32) !void {
    const a = s.allocator();
    const first = try a.alloc(u8, 16384);
    const second = try a.alloc(u8, 16384);
    // Free out of allocation order; the group's other live states must survive.
    a.free(first);
    a.free(second);
    add(s, x);
}
fn injectedMerge(fcinfo: pg.FunctionCallInfo, s: *Managed, r: ?*const Total) !void {
    try std.testing.expect(fcinfo != null);
    merge(s, r);
}
fn injectedSerial(s: *const Total, fcinfo: pg.FunctionCallInfo) ![]const u8 {
    try std.testing.expect(fcinfo != null);
    return serial(s);
}
fn injectedDeserial(fcinfo: pg.FunctionCallInfo, bytes: []const u8) !Total {
    try std.testing.expect(fcinfo != null);
    return deserial(bytes);
}

pub fn testManagedNativeAbiTransportAndOwnership() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(declarations, .{});
    var infos: [5]pg.FmgrInfo = undefined;
    try loadInfo("pgzx_managed_step(internal,integer)", &infos[0]);
    try loadInfo("pgzx_managed_merge(internal,internal)", &infos[1]);
    try loadInfo("pgzx_managed_final(internal)", &infos[2]);
    try loadInfo("pgzx_managed_serial(internal)", &infos[3]);
    try loadInfo("pgzx_managed_deserial(bytea,internal)", &infos[4]);
    var storage: [@sizeOf(pg.FunctionCallInfoBaseData) + 2 * @sizeOf(pg.NullableDatum)]u8 align(@alignOf(pg.FunctionCallInfoBaseData)) = @splat(0);
    const call: pg.FunctionCallInfo = @ptrCast(&storage);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, null));
    try std.testing.expectError(error.SqlAggregateContext, boundary.invoke(finish, Signature, .final, call));
    var wrong = pg.Node{ .type = pg.T_WindowAggState };
    call.*.context = &wrong;
    try std.testing.expectError(error.SqlAggregateContext, boundary.invoke(finish, Signature, .final, call));
    var aggregate: pg.AggState = std.mem.zeroes(pg.AggState);
    aggregate.ss.ps.type = pg.T_AggState;
    call.*.context = @ptrCast(&aggregate);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));
    call.*.flinfo = &infos[2];
    call.*.nargs = 1;
    call.*.args()[0] = .{ .value = 1, .isnull = false };
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));
    call.*.args()[0] = nil;
    try std.testing.expect((try boundary.invoke(finish, Signature, .final, call)).isnull);
    infos[2].fn_strict = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));
    infos[2].fn_strict = false;
    infos[2].fn_retset = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));
    infos[2].fn_retset = false;
    call.*.nargs = 0;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));

    var temporary = try pgzx.mem.createAllocSetContext("managed transport test", .{ .parent = pg.CurrentMemoryContext });
    defer temporary.deinit();
    var group = try pgzx.mem.createAllocSetContext("managed group test", .{ .parent = pg.CurrentMemoryContext });
    defer group.deinit();
    var context: pg.ExprContext = std.mem.zeroes(pg.ExprContext);
    context.ecxt_per_tuple_memory = group.ctx;
    // Deserialization works with no curaggcontext and no Aggref.
    call.*.flinfo = &infos[4];
    call.*.nargs = 2;
    const bytes = try sql.Bytea.fromSlice("7");
    call.*.args()[0] = try codec.encode(sql.Bytea, bytes, pg.BYTEAOID, pg.CurrentMemoryContext);
    call.*.args()[1] = nil;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(deserial, Signature, .deserial, call));
    call.*.args()[1] = .{ .value = 1, .isnull = false };
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(deserial, Signature, .deserial, call));
    call.*.args()[1] = dummy;
    infos[4].fn_strict = false;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(deserial, Signature, .deserial, call));
    infos[4].fn_strict = true;
    const previous = pg.MemoryContextSwitchTo(temporary.ctx);
    const restored = boundary.invoke(injectedDeserial, Signature, .deserial, call) catch |e| {
        _ = pg.MemoryContextSwitchTo(previous);
        return e;
    };
    _ = pg.MemoryContextSwitchTo(previous);
    call.*.flinfo = &infos[3];
    call.*.nargs = 1;
    call.*.args()[0] = restored;
    const encoded = try boundary.invoke(injectedSerial, Signature, .serial, call);
    const wire = try codec.decode(sql.Bytea, encoded, pg.BYTEAOID, .argument);
    try std.testing.expectEqualStrings("7", wire.bytes());
    call.*.flinfo = &infos[1];
    call.*.nargs = 2;
    call.*.args()[0] = nil;
    call.*.args()[1] = restored;
    try std.testing.expectError(error.SqlAggregateContext, boundary.invoke(merge, Signature, .combine, call));
    aggregate.curaggcontext = &context;
    const owned = try boundary.invoke(injectedMerge, Signature, .combine, call);
    for ([_]pg.NullableDatum{ restored, owned }) |state| {
        try std.testing.expect(state.value % @alignOf(Total) == 0);
    }
    temporary.reset();
    call.*.flinfo = &infos[2];
    call.*.nargs = 1;
    call.*.args()[0] = restored;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));
    call.*.args()[0] = owned;
    try std.testing.expectEqual(7, try pgzx.datum.fromNullableDatum(i64, try boundary.invoke(finish, Signature, .final, call)));

    // Same physical layout is not the same Zig state identity.
    const Other = struct { n: i128 };
    const Foreign = struct {
        fn result(_: ?*const Other) ?i64 {
            return null;
        }
    };
    const ForeignSignature = struct {
        pub const State = Other;
        pub const final = Signature.final;
    };
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(Foreign.result, ForeignSignature, .final, call));
    // A valid state owned by another group is not a mutable left state.
    var other_group = try pgzx.mem.createAllocSetContext("other managed group", .{ .parent = pg.CurrentMemoryContext });
    defer other_group.deinit();
    context.ecxt_per_tuple_memory = other_group.ctx;
    call.*.flinfo = &infos[1];
    call.*.nargs = 2;
    call.*.args()[1] = nil;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(merge, Signature, .combine, call));
    context.ecxt_per_tuple_memory = group.ctx;
    const reused = try boundary.invoke(merge, Signature, .combine, call);
    try std.testing.expectEqual(owned.value, reused.value);
    group.reset();
    call.*.flinfo = &infos[2];
    call.*.nargs = 1;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(finish, Signature, .final, call));

    const before = pg.MemoryContextMemAllocated(group.ctx, true);
    call.*.flinfo = &infos[0];
    call.*.nargs = 2;
    var survivor = nil;
    for (0..512) |_| {
        call.*.args()[0] = survivor;
        call.*.args()[1] = try pgzx.datum.toNullableDatum(@as(i32, 1));
        survivor = try boundary.invoke(churn, Signature, .step, call);
        call.*.args()[0] = nil;
        call.*.args()[1] = nil;
        try std.testing.expect((try boundary.invoke(clear, Signature, .step, call)).isnull);
        call.*.args()[1] = try pgzx.datum.toNullableDatum(@as(i32, 4));
        const a = try boundary.invoke(add, Signature, .step, call);
        const b = try boundary.invoke(add, Signature, .step, call);
        call.*.args()[1] = nil;
        for ([_]pg.NullableDatum{ a, b }) |state| {
            call.*.args()[0] = state;
            try std.testing.expect((try boundary.invoke(clear, Signature, .step, call)).isnull);
            try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(add, Signature, .step, call));
        }
    }
    call.*.flinfo = &infos[2];
    call.*.nargs = 1;
    call.*.args()[0] = survivor;
    try std.testing.expectEqual(512, try pgzx.datum.fromNullableDatum(i64, try boundary.invoke(finish, Signature, .final, call)));
    call.*.flinfo = &infos[0];
    call.*.nargs = 2;
    try std.testing.expect(pg.MemoryContextMemAllocated(group.ctx, true) <= before + 65536);
    // Failed callbacks must unwind their own defers and release new box memory.
    call.*.args()[0] = nil;
    call.*.args()[1] = try pgzx.datum.toNullableDatum(@as(i32, 0));
    try std.testing.expectError(error.ManagedCallbackFailed, boundary.invoke(failingStep, Signature, .step, call));
    try std.testing.expect(cleaned);
    try std.testing.expect(pg.MemoryContextMemAllocated(group.ctx, true) <= before + 65536);
    const bad = try sql.Bytea.fromSlice("not decimal");
    call.*.flinfo = &infos[4];
    call.*.args()[0] = try codec.encode(sql.Bytea, bad, pg.BYTEAOID, pg.CurrentMemoryContext);
    call.*.args()[1] = dummy;
    try std.testing.expectError(error.InvalidCustomLength, boundary.invoke(deserial, Signature, .deserial, call));
}

// Test observations only; never aggregate/group state.
var cleaned = false;
fn wasCleaned() bool {
    return cleaned;
}
fn failingStep(s: *Managed, mode: ?i32) !void {
    cleaned = false;
    defer cleaned = true;
    _ = try s.allocator().alloc(u8, 8192);
    switch (mode orelse 0) {
        0 => return error.ManagedCallbackFailed,
        1 => _ = try sql.Numeric.parse("invalid managed numeric"),
        2 => {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
        },
        3 => _ = sql.Numeric.parse("invalid managed numeric") catch return,
        4 => _ = sql.Numeric.parse("invalid managed numeric") catch return error.ManagedCallbackFailed,
        else => add(s, mode),
    }
}
const failingParts = .{
    .step = .{ .symbol = "pgzx_managed_fail_step", .func = failingStep },
    .combine = .{ .symbol = "pgzx_managed_fail_merge", .func = merge },
    .final = .{ .symbol = "pgzx_managed_fail_final", .func = finish },
    .serial = .{ .symbol = "pgzx_managed_fail_serial", .func = serial },
    .deserial = .{ .symbol = "pgzx_managed_fail_deserial", .func = deserial },
};

pub fn testManagedMetadataDoesNotInspectBodies() !void {
    const Reflect = struct {
        fn step(_: *Managed, _: ?i32, _: pg.FunctionCallInfo) void {
            @compileError("managed step body reflected");
        }
        fn combine(_: *Managed, _: pg.FunctionCallInfo, _: ?*const Total) void {
            @compileError("managed combine body reflected");
        }
        fn final(_: pg.FunctionCallInfo, _: ?*const Total) ?i64 {
            @compileError("managed final body reflected");
        }
        fn serial(_: *const Total) []const u8 {
            @compileError("managed serial body reflected");
        }
        fn deserial(_: []const u8) Total {
            @compileError("managed deserial body reflected");
        }
    };
    const S = parallel.signature(.{
        .step = .{ .symbol = "reflect_step", .func = Reflect.step },
        .combine = .{ .symbol = "reflect_combine", .func = Reflect.combine },
        .final = .{ .symbol = "reflect_final", .func = Reflect.final },
        .serial = .{ .symbol = "reflect_serial", .func = Reflect.serial },
        .deserial = .{ .symbol = "reflect_deserial", .func = Reflect.deserial },
    });
    try std.testing.expect(sql.describe(Managed) == null);
    try std.testing.expect(sql.describe(*Managed) == null);
    try std.testing.expectEqual(1, S.inputs.len);
    try std.testing.expectEqual(2, S.deserial.inputs.len);
    try std.testing.expectEqual(@as(pg.Oid, pg.INTERNALOID), try S.deserial.inputs[1].resolve());
    try std.testing.expectEqual(@as(pg.Oid, pg.BYTEAOID), try S.serial.result.resolve());
    try std.testing.expectEqual(@as(pg.Oid, pg.INT8OID), try S.final.result.resolve());
}

comptime {
    sql.parallelAggregate(parts);
    sql.parallelAggregate(failingParts);
    sql.function("pgzx_managed_cleaned", wasCleaned);
}
