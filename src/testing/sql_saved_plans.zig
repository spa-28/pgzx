const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const P = struct { n: i32 };

pub fn testSavedTransferBeforeAndAfterUseAndStaleAliases() !void {
    var stale_local: pgzx.spi.Plan(P) = undefined;
    var saved = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var p = try s.prepare(P, "SELECT $1::integer + 1");
        defer p.close() catch {};
        stale_local = p;
        const kept = try p.keep();
        try std.testing.expectError(error.SPIClosed, p.keep());
        try std.testing.expectError(error.SPIClosed, stale_local.keep());
        try std.testing.expectError(error.SPIClosed, stale_local.exec(.{ .n = 0 }, .{}));
        try stale_local.close();
        try p.close();
        break :blk kept;
    };
    errdefer saved.close() catch {};
    var alias = saved;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        try std.testing.expectError(error.SPIWrongSession, stale_local.keep());
        var rows = try saved.queryTyped(s, i32, .{ .n = 41 }, .{});
        defer rows.deinit();
        try std.testing.expectEqual(42, (try rows.next()).?);
        var p = try s.prepare(P, "SELECT $1::integer + 2");
        defer p.close() catch {};
        var used = try p.queryTyped(i32, .{ .n = 40 }, .{});
        used.deinit();
        var after_use = try p.keep();
        defer after_use.close() catch {};
        var again = try after_use.queryTyped(s, i32, .{ .n = 40 }, .{});
        defer again.deinit();
        try std.testing.expectEqual(42, (try again.next()).?);
    }
    try saved.close();
    try saved.close();
    try alias.close();
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var replacement_local = try s.prepare(P, "SELECT $1::integer + 3");
    defer replacement_local.close() catch {};
    var replacement = try replacement_local.keep();
    defer replacement.close() catch {};
    try std.testing.expectError(error.SPIClosed, alias.query(s, .{ .n = 0 }, .{}));
    try alias.close();
    var rows = try replacement.queryTyped(s, i32, .{ .n = 39 }, .{});
    defer rows.deinit();
    try std.testing.expectEqual(42, (try rows.next()).?);
    var local = try s.prepare(P, "SELECT $1::integer");
    var old = local;
    try local.close();
    var next = try s.prepare(P, "SELECT $1::integer");
    defer next.close() catch {};
    try std.testing.expectError(error.SPIClosed, old.keep());
    try std.testing.expectError(error.SPIClosed, old.query(.{ .n = 1 }, .{}));
    try old.close();
    try std.testing.expectEqual(@as(isize, pg.SPI_OK_SELECT), try next.exec(.{ .n = 42 }, .{}));
}

pub fn testSavedDestinationNullArraysCursorAndSessionIsolation() !void {
    const A = sql.Array([]const u8);
    const Params = struct { text: ?[]const u8, a: ?A };
    var creating: pgzx.spi.Session = undefined;
    var saved = blk: {
        creating = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var scratch = try pgzx.mem.createTempAllocSet("saved caller", .{ .parent = creating.work });
        defer scratch.deinit();
        const statement = try scratch.allocator().dupeSentinel(u8, "SELECT $1,$2,n FROM generate_series(1,3) n", 0);
        var p = try creating.prepare(Params, statement);
        defer p.close() catch {};
        break :blk try p.keep();
    };
    defer saved.close() catch {};
    try std.testing.expectError(error.SPIClosed, saved.query(creating, .{ .text = null, .a = null }, .{}));
    const destination = pg.CurrentMemoryContext;
    var copied: []const u8 = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        const input: Params = .{ .text = "destination", .a = try A.init(&.{2}, &.{-2}, &.{ "array", null }) };
        try std.testing.expectError(error.SPIWrongSession, saved.query(creating, input, .{}));
        try std.testing.expectError(error.SPIInvalidCount, saved.query(s, input, .{ .limit = -1 }));
        try std.testing.expectError(error.InvalidSqlText, saved.query(s, .{ .text = "bad\x00", .a = null }, .{}));
        var rows = try saved.query(s, input, .{ .read_only = true, .limit = 1 });
        defer rows.deinit();
        try std.testing.expect(rows.next());
        copied = try rows.get([]const u8, 1);
        try std.testing.expectEqualStrings("array", (try rows.get(A, 2)).elements[0].?);
        try std.testing.expect(!rows.next());
        var cursor = try saved.cursor(s, input, .{ .read_only = true, .limit = 2 });
        defer cursor.close() catch {};
        // The portal owns its plan/parameters independently of the saved owner.
        try saved.close();
        var batch = try cursor.fetch(1);
        defer batch.deinit();
        try std.testing.expect(batch.next());
        try std.testing.expectEqualStrings("destination", try batch.getBorrowed([]const u8, 1));
        {
            const child = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            try std.testing.expectError(error.SPIWrongSession, cursor.fetch(1));
            var p = try child.prepare(Params, "SELECT $1,$2");
            defer p.close() catch {};
            var kept = try p.keep();
            defer kept.close() catch {};
            try std.testing.expectError(error.SPIWrongSession, kept.query(s, input, .{}));
            var nulls = try kept.query(child, .{ .text = null, .a = null }, .{});
            defer nulls.deinit();
            try std.testing.expect(nulls.next());
            try std.testing.expect((try nulls.get(?[]const u8, 1)) == null);
            try std.testing.expect((try nulls.get(?A, 2)) == null);
        }
        var second = try cursor.fetch(10);
        defer second.deinit();
        try std.testing.expect(second.next());
        try std.testing.expectEqual(2, try second.get(i32, 3));
        try std.testing.expectEqualStrings("destination", try batch.getBorrowed([]const u8, 1));
        var end = try cursor.fetch(10);
        defer end.deinit();
        try std.testing.expect(!end.next());
        try cursor.close();
        try cursor.close();
    }
    try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(copied.ptr)));
    try std.testing.expectEqualStrings("destination", copied);
}

pub fn testSavedKeepFreeAndExecMemoryIsBounded() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE TEMP TABLE saved_memory(n integer) ON COMMIT DROP", .{});
    // Warm both PostgreSQL's caches and the live-handle allocation classes.
    for (0..20) |_| {
        var p = try s.prepare(P, "SELECT $1::integer");
        var kept = try p.keep();
        defer kept.close() catch {};
        _ = try kept.exec(s, .{ .n = 7 }, .{});
        try kept.close();
    }
    const before = pg.MemoryContextMemAllocated(pg.TopMemoryContext, true);
    for (0..10_000) |_| {
        var p = try s.prepare(P, "SELECT $1::integer");
        defer p.close() catch {};
        var kept = try p.keep();
        defer kept.close() catch {};
        try std.testing.expectEqual(@as(isize, pg.SPI_OK_SELECT), try kept.exec(s, .{ .n = 7 }, .{}));
        try kept.close();
    }
    const after = pg.MemoryContextMemAllocated(pg.TopMemoryContext, true);
    if (after > before + 256 * 1024) pgzx.elog.ereport(@src(), .Info, .{pgzx.elog.errmsg("saved keep/free memory: before={d}, after={d}, growth={d}", .{ before, after, after - before })});
    try std.testing.expect(after <= before + 256 * 1024);
    var insert = try s.prepare(P, "INSERT INTO saved_memory VALUES($1)");
    defer insert.close() catch {};
    var kept = try insert.keep();
    defer kept.close() catch {};
    try std.testing.expectError(error.SPINotCursor, kept.cursor(s, .{ .n = 8 }, .{}));
    try std.testing.expectEqual(@as(isize, pg.SPI_OK_INSERT), try kept.exec(s, .{ .n = 7 }, .{}));
    var rows = try s.queryTyped(i64, "SELECT count(*) FROM saved_memory", .{});
    defer rows.deinit();
    try std.testing.expectEqual(1, (try rows.next()).?);
}

pub fn testSavedAndLocalManyLivePlansNonLifoGrowthAndStaleAliases() !void {
    const count: usize = 2048;
    var saved: [count]pgzx.spi.SavedPlan(P) = undefined;
    var initialized: usize = 0;
    defer for (saved[0..initialized]) |*p| p.close() catch {};
    const outer = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var parent = try outer.prepare(P, "SELECT $1::integer + 1");
    defer parent.close() catch {};
    var abandoned: pgzx.spi.Plan(P) = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var local: [count]pgzx.spi.Plan(P) = undefined;
        var statement: [96]u8 = undefined;
        for (0..count) |i| {
            const text = try std.mem.printSentinel(&statement, "SELECT $1::integer + {d}", .{i}, 0);
            local[i] = try s.prepare(P, text);
            var p = try s.prepare(P, text);
            const original = p.serial;
            saved[i] = try p.keep();
            initialized += 1;
            try std.testing.expect(original != saved[i].serial);
        }
        var stale_local = local[0];
        var stale_saved = saved[0];
        // Every slot is visited, including the oldest, with thousands of owners
        // simultaneously live. No wall-clock threshold: paired ReleaseSafe
        // measurements cover lookup scaling separately.
        for (0..2) |pass| {
            for (0..count) |step| {
                const i = (step * 109 + 37) % count;
                const offset: i32 = @intCast(i + if (pass == 1 and i % 2 == 0) count else 0);
                var rows = try local[i].queryTyped(i32, .{ .n = 7 }, .{});
                try std.testing.expectEqual(offset + 7, (try rows.next()).?);
                rows.deinit();
                var kept = try saved[i].queryTyped(s, i32, .{ .n = -7 }, .{});
                try std.testing.expectEqual(offset - 7, (try kept.next()).?);
                kept.deinit();
            }
            if (pass == 1) break;
            // Remove half in a different permutation, then refill the holes.
            // Swap-removal must not change any surviving serial's identity.
            for (0..count / 2) |step| {
                const i = ((step * 53 + 19) % (count / 2)) * 2;
                try local[i].close();
                try saved[i].close();
            }
            for (0..count / 2) |step| {
                const i = ((step * 29 + 11) % (count / 2)) * 2;
                const text = try std.mem.printSentinel(&statement, "SELECT $1::integer + {d}", .{i + count}, 0);
                local[i] = try s.prepare(P, text);
                var p = try s.prepare(P, text);
                saved[i] = try p.keep();
            }
            try std.testing.expectError(error.SPIClosed, stale_local.query(.{ .n = 0 }, .{}));
            try std.testing.expectError(error.SPIClosed, stale_local.keep());
            try std.testing.expectError(error.SPIClosed, stale_saved.query(s, .{ .n = 0 }, .{}));
            try stale_local.close();
            try stale_local.close();
            try stale_saved.close();
            try stale_saved.close();
        }
        // Leave the entire local index to nested SPI frame cleanup. The saved
        // index must survive, without retaining its creating frame's storage.
        abandoned = local[1];
    }
    try std.testing.expectError(error.SPIWrongSession, abandoned.query(.{ .n = 0 }, .{}));
    for (0..count) |step| {
        const i = (step * 157 + 23) % count;
        const offset: i32 = @intCast(i + if (i % 2 == 0) count else 0);
        var rows = try saved[i].queryTyped(outer, i32, .{ .n = 3 }, .{});
        try std.testing.expectEqual(offset + 3, (try rows.next()).?);
        rows.deinit();
        var alias = saved[i];
        try saved[i].close();
        try saved[i].close();
        try std.testing.expectError(error.SPIClosed, alias.exec(outer, .{ .n = 0 }, .{}));
        try alias.close();
    }
    var rows = try parent.queryTyped(i32, .{ .n = 41 }, .{});
    defer rows.deinit();
    try std.testing.expectEqual(42, (try rows.next()).?);
}

const Mood = sql.Enum(.{ .schema = "pgzx_saved", .name = "mood" }, enum { ok, sad });

pub fn testSavedReplacedNamedAndArrayOidsEvenWhenNull() !void {
    @import("fmgr.zig").requireDisposable() catch return error.SkipZigTest;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA pgzx_saved; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad')", .{});
    defer _ = pgzx.spi.exec("DROP SCHEMA pgzx_saved CASCADE", .{}) catch {};
    var scalar = try s.prepare(struct { m: ?Mood }, "SELECT $1");
    defer scalar.close() catch {};
    var a = try s.prepare(struct { m: ?sql.Array(Mood) }, "SELECT $1");
    defer a.close() catch {};
    var saved = try scalar.keep();
    defer saved.close() catch {};
    var array = try a.keep();
    defer array.close() catch {};
    var initial = try saved.queryTyped(s, ?Mood, .{ .m = .{ .value = .sad } }, .{});
    try std.testing.expectEqual(Mood.EnumType.sad, (try initial.next()).?.?.value);
    initial.deinit();
    _ = try pgzx.spi.exec("DROP TYPE pgzx_saved.mood; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad')", .{});
    try std.testing.expectError(error.SqlTypeMismatch, saved.query(s, .{ .m = null }, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, array.cursor(s, .{ .m = null }, .{}));
    var fresh = try s.prepare(struct { m: ?sql.Array(Mood) }, "SELECT $1");
    defer fresh.close() catch {};
    var kept = try fresh.keep();
    defer kept.close() catch {};
    var nulls = try kept.queryTyped(s, ?sql.Array(Mood), .{ .m = null }, .{});
    defer nulls.deinit();
    try std.testing.expect((try nulls.next()).? == null);
    var values = try kept.queryTyped(s, sql.Array(Mood), .{ .m = try sql.Array(Mood).init(&.{2}, &.{1}, &.{ .{ .value = .ok }, null }) }, .{});
    defer values.deinit();
    const value = (try values.next()).?;
    try std.testing.expectEqual(Mood.EnumType.ok, value.elements[0].?.value);
    try std.testing.expect(value.elements[1] == null);
}

const Box = sql.Composite(.{ .schema = "pgzx_saved", .name = "box" }, struct { m: ?Mood });

pub fn testSavedAndLocalRejectReplacedNestedOidsEvenWhenNull() !void {
    @import("fmgr.zig").requireDisposable() catch return error.SkipZigTest;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA pgzx_saved; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad'); CREATE TYPE pgzx_saved.box AS (m pgzx_saved.mood)", .{});
    defer _ = pgzx.spi.exec("DROP SCHEMA pgzx_saved CASCADE", .{}) catch {};
    const Params = struct { box: ?Box, boxes: ?sql.Array(Box) };
    var local = try s.prepare(Params, "SELECT $1,$2");
    defer local.close() catch {};
    var p = try s.prepare(Params, "SELECT $1,$2");
    defer p.close() catch {};
    var saved = try p.keep();
    defer saved.close() catch {};
    _ = try pgzx.spi.exec("ALTER TYPE pgzx_saved.mood RENAME TO prior; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad'); ALTER TYPE pgzx_saved.box ALTER ATTRIBUTE m TYPE pgzx_saved.mood", .{});
    const input: Params = .{ .box = null, .boxes = null };
    try std.testing.expectError(error.SqlTypeMismatch, local.query(input, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, local.cursor(input, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, saved.exec(s, input, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, saved.cursor(s, input, .{}));
    var fresh = try s.prepare(Params, "SELECT $1,$2");
    defer fresh.close() catch {};
    var rows = try fresh.query(input, .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
}

const Empty = struct {};
var busy_saved: ?*pgzx.spi.SavedPlan(Empty) = null;
var busy_local: ?*pgzx.spi.Plan(Empty) = null;
var callback_count: usize = 0;

fn busyCallback() !i32 {
    callback_count += 1;
    if (busy_saved) |p| try std.testing.expectError(error.SPIPlanBusy, p.close());
    if (busy_local) |p| {
        try std.testing.expectError(error.SPIPlanBusy, p.close());
        try std.testing.expectError(error.SPIPlanBusy, p.keep());
    }
    // Force live-set growth/changes while the outer statement is in native SPI.
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(Empty, "SELECT 9::int4");
    defer p.close() catch {};
    var kept = try p.keep();
    defer kept.close() catch {};
    var rows = try kept.queryTyped(s, i32, .{}, .{});
    defer rows.deinit();
    return (try rows.next()).?;
}

pub fn testSavedReentrantNativeExecutionCannotFreeOrTransfer() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.saved_busy() RETURNS integer AS '$libdir/pgzx_unit','pgzx_saved_busy' LANGUAGE C", .{});
    callback_count = 0;
    var local = try s.prepare(Empty, "SELECT pg_temp.saved_busy()");
    defer local.close() catch {};
    var local_alias = local;
    busy_local = &local_alias;
    defer busy_local = null;
    var rows = try local.queryTyped(i32, .{}, .{});
    rows.deinit();
    busy_local = null;
    var saved = try local.keep();
    defer saved.close() catch {};
    var alias = saved;
    busy_saved = &alias;
    defer busy_saved = null;
    for (0..2) |_| {
        var result = try saved.queryTyped(s, i32, .{}, .{});
        defer result.deinit();
        try std.testing.expectEqual(9, (try result.next()).?);
    }
    try std.testing.expectEqual(3, callback_count);
    busy_saved = null;
    try saved.close();
}

const HookCodec = struct {
    pub const Value = []const u8;
    pub const storage: sql.StorageLayout = .{ .length = null, .alignment = .int };
    pub fn decode(bytes: []const u8) !Value {
        return bytes;
    }
    pub fn encode(bytes: Value) ![]const u8 {
        if (encode_hook) |hook| try hook();
        return bytes;
    }
};
const HookText = sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, HookCodec);
const HP = struct { text: HookText, m: ?Mood = null };
var encode_hook: ?*const fn () anyerror!void = null;
var encoding_local: ?*pgzx.spi.Plan(HP) = null;
var encoding_saved: ?*pgzx.spi.SavedPlan(HP) = null;
var child_session: ?pgzx.spi.Session = null;

pub fn testSavedLocalAndHeldBindProtectExecutingFrame() !void {
    const Probe = struct {
        var calls: usize = 0;
        var finished = false;
        var reset = pg.MemoryContextCallback{ .func = onReset, .arg = null };

        fn onReset(_: ?*anyopaque) callconv(.c) void {
            finished = true;
        }

        fn encode() !void {
            const scratch = pg.CurrentMemoryContext;
            {
                const child = try pgzx.spi.connect();
                defer pgzx.spi.finish();
                var rows = try child.queryTyped(i32, "SELECT 42", .{});
                defer rows.deinit();
                try std.testing.expectEqual(42, (try rows.next()).?);
            }
            try std.testing.expect(pg.CurrentMemoryContext == scratch);
            pgzx.spi.finish();
            // Never hand bytes back to an encoder whose destination was freed.
            if (finished) return error.BindSessionFinished;
            calls += 1;
        }
    };
    Probe.calls = 0;
    Probe.finished = false;
    const s = try pgzx.spi.connect();
    pg.MemoryContextRegisterResetCallback(s.work, &Probe.reset);
    defer if (!Probe.finished) pgzx.spi.finish();
    // Keep the encoder's return context live even if the guard regresses.
    _ = pg.MemoryContextSwitchTo(s.destination);
    encode_hook = Probe.encode;
    defer encode_hook = null;
    const Params = struct { text: HookText };
    const input: Params = .{ .text = .{ .value = "bound" } };
    const query = "SELECT $1::text = 'bound'";
    var local = try s.prepare(Params, query);
    defer local.close() catch {};
    {
        var rows = try local.queryTyped(bool, input, .{});
        defer rows.deinit();
        try std.testing.expect((try rows.next()).?);
    }
    var cursor = try local.cursor(input, .{});
    try cursor.close();
    var saved = try local.keep();
    defer saved.close() catch {};
    {
        var rows = try saved.queryTyped(s, bool, input, .{});
        defer rows.deinit();
        try std.testing.expect((try rows.next()).?);
    }
    var retained = try saved.cursor(s, input, .{});
    try retained.close();
    {
        var held = try s.openHoldScroll(Params, query, input);
        defer held.close(s) catch {};
        var batch = (try held.fetch(s, .forward_all)).typed(bool);
        defer batch.deinit();
        try std.testing.expect((try batch.next()).?);
    }
    try std.testing.expectEqual(5, Probe.calls);
    // An error must also release the guard so normal teardown still works.
    encode_hook = failEncode;
    try std.testing.expectError(error.SavedEncoderRejected, s.openHold(Params, query, input));
    pgzx.spi.finish();
    try std.testing.expect(Probe.finished);
}

fn duringEncode() !void {
    if (encoding_local) |p| {
        try std.testing.expectError(error.SPIPlanBusy, p.keep());
        try std.testing.expectError(error.SPIPlanBusy, p.close());
    }
    if (encoding_saved) |p| try std.testing.expectError(error.SPIPlanBusy, p.close());
}
fn failEncode() !void {
    try duringEncode();
    return error.SavedEncoderRejected;
}
fn changeFrame() !void {
    child_session = try pgzx.spi.connect();
}
fn changeOid() !void {
    _ = try pgzx.spi.exec("DROP TYPE pgzx_saved.mood; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad')", .{});
}

pub fn testSavedAndLocalBindGuardsAndPostHookValidation() !void {
    @import("fmgr.zig").requireDisposable() catch return error.SkipZigTest;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA pgzx_saved; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad')", .{});
    defer _ = pgzx.spi.exec("DROP SCHEMA pgzx_saved CASCADE", .{}) catch {};
    var p = try s.prepare(HP, "SELECT $1,$2");
    defer p.close() catch {};
    var alias = p;
    encoding_local = &alias;
    defer encoding_local = null;
    encode_hook = duringEncode;
    defer encode_hook = null;
    const input: HP = .{ .text = .{ .value = "hook" } };
    var initial = try p.query(input, .{});
    initial.deinit();
    encode_hook = failEncode;
    try std.testing.expectError(error.SavedEncoderRejected, p.cursor(input, .{}));
    encode_hook = changeFrame;
    try std.testing.expectError(error.SPIWrongSession, p.query(input, .{}));
    try std.testing.expect(child_session != null);
    pgzx.spi.finish();
    child_session = null;
    encoding_local = null;
    encode_hook = null;
    var saved = try p.keep();
    defer saved.close() catch {};
    var saved_alias = saved;
    encoding_saved = &saved_alias;
    defer encoding_saved = null;
    encode_hook = failEncode;
    try std.testing.expectError(error.SavedEncoderRejected, saved.query(s, input, .{}));
    encode_hook = duringEncode;
    var cursor = try saved.cursor(s, input, .{});
    try cursor.close();
    encode_hook = changeFrame;
    try std.testing.expectError(error.SPIWrongSession, saved.query(s, input, .{}));
    try std.testing.expect(child_session != null);
    pgzx.spi.finish();
    child_session = null;
    encode_hook = null;
    var recovered = try saved.query(s, input, .{});
    recovered.deinit();
    encode_hook = changeOid;
    try std.testing.expectError(error.SqlTypeMismatch, saved.cursor(s, input, .{}));
    encode_hook = null;
    encoding_saved = null;
    try saved.close();
}

fn changeNestedOid() !void {
    _ = try pgzx.spi.exec("ALTER TYPE pgzx_saved.mood RENAME TO prior; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad'); ALTER TYPE pgzx_saved.box ALTER ATTRIBUTE m TYPE pgzx_saved.mood", .{});
}

pub fn testSavedAndLocalRejectNestedOidMutationAfterCustomEncoding() !void {
    @import("fmgr.zig").requireDisposable() catch return error.SkipZigTest;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE TEMP SEQUENCE saved_nested_ticks", .{});
    inline for (.{ false, true }) |retained| {
        inline for (.{ false, true }) |cursor| {
            _ = try pgzx.spi.exec("CREATE SCHEMA pgzx_saved; CREATE TYPE pgzx_saved.mood AS ENUM ('ok','sad'); CREATE TYPE pgzx_saved.box AS (m pgzx_saved.mood)", .{});
            defer _ = pgzx.spi.exec("DROP SCHEMA pgzx_saved CASCADE", .{}) catch {};
            const Params = struct { first: ?Box, hook: HookText };
            var p = try s.prepare(Params, "SELECT nextval('saved_nested_ticks') WHERE $2 IS NOT NULL");
            defer p.close() catch {};
            var owner = if (retained) try p.keep() else p;
            defer owner.close() catch {};
            // Encode the old composite before the later custom hook replaces
            // its inner enum, leaving the composite and array OIDs unchanged.
            const input: Params = .{ .first = .{ .value = .{ .m = .{ .value = .ok } } }, .hook = .{ .value = "hook" } };
            encode_hook = changeNestedOid;
            defer encode_hook = null;
            if (retained) {
                if (cursor) try std.testing.expectError(error.SqlTypeMismatch, owner.cursor(s, input, .{})) else try std.testing.expectError(error.SqlTypeMismatch, owner.query(s, input, .{}));
            } else {
                if (cursor) try std.testing.expectError(error.SqlTypeMismatch, owner.cursor(input, .{})) else try std.testing.expectError(error.SqlTypeMismatch, owner.query(input, .{}));
            }
            encode_hook = null;
        }
    }
    var rows = try s.queryTyped(bool, "SELECT is_called FROM saved_nested_ticks", .{});
    defer rows.deinit();
    try std.testing.expect(!(try rows.next()).?);
}

var transition_saved: ?*pgzx.spi.SavedPlan(P) = null;
fn transition(t: *sql.Trigger) !sql.TriggerAction {
    const HookParams = struct { text: HookText };
    var encoded = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var p = try s.prepare(HookParams, "SELECT $1");
        defer p.close() catch {};
        break :blk try p.keep();
    };
    defer encoded.close() catch {};
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    var p = try tables.session.prepare(Empty, "SELECT n FROM curr");
    defer p.close() catch {};
    try std.testing.expectError(error.SPITransitionPlan, p.keep());
    var local = try p.queryTyped(i32, .{}, .{});
    defer local.deinit();
    try std.testing.expectEqual(42, (try local.next()).?);
    // No SQL-text heuristic: an unrelated local statement is restricted too.
    var plain = try tables.session.prepare(Empty, "SELECT 1");
    defer plain.close() catch {};
    try std.testing.expectError(error.SPITransitionPlan, plain.keep());
    const kept = transition_saved.?;
    try std.testing.expectError(error.SPITransitionPlan, kept.query(tables.session, .{ .n = 0 }, .{}));
    try std.testing.expectError(error.SPITransitionPlan, kept.queryTyped(tables.session, i32, .{ .n = 0 }, .{}));
    try std.testing.expectError(error.SPITransitionPlan, kept.exec(tables.session, .{ .n = 0 }, .{}));
    try std.testing.expectError(error.SPITransitionPlan, kept.cursor(tables.session, .{ .n = 0 }, .{}));
    encode_hook = failEncode;
    defer encode_hook = null;
    try std.testing.expectError(error.SPITransitionPlan, encoded.query(tables.session, .{ .text = .{ .value = "not encoded" } }, .{}));
    encode_hook = null;
    const child = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var ordinary = try child.prepare(Empty, "SELECT 73::int4");
    defer ordinary.close() catch {};
    var nested = try ordinary.keep();
    defer nested.close() catch {};
    var rows = try kept.queryTyped(child, i32, .{ .n = 41 }, .{});
    defer rows.deinit();
    try std.testing.expectEqual(42, (try rows.next()).?);
    return .proceed;
}

pub fn testSavedTransitionFramesRejectUnmarkedPlansAndSavedExecution() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(P, "SELECT $1::int4 + 1");
    defer p.close() catch {};
    var saved = try p.keep();
    defer saved.close() catch {};
    transition_saved = &saved;
    defer transition_saved = null;
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.saved_transition() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_saved_transition' LANGUAGE C;
        \\CREATE TEMP TABLE saved_transition(n integer) ON COMMIT DROP;
        \\CREATE TRIGGER saved AFTER INSERT ON saved_transition REFERENCING NEW TABLE AS curr FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.saved_transition();
        \\INSERT INTO saved_transition VALUES(42);
    , .{});
}

var pending_closed = false;

fn savedPendingError(read_only: bool, after_finish: bool) !void {
    var saved = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var p = try s.prepare(Empty, if (read_only) "/*pgzx-pending-error*/ INSERT INTO saved_readonly VALUES(1)" else "/*pgzx-pending-error*/ SELECT 1/0");
        defer p.close() catch {};
        break :blk try p.keep();
    };
    defer saved.close() catch {};
    const failure = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        const failure = if (saved.exec(s, .{}, .{ .read_only = read_only })) |_| return error.ExpectedNativeError else |e| e;
        if (failure != error.PGErrorStack) return failure;
        if (!after_finish) {
            try saved.close();
            try saved.close();
            pending_closed = saved.serial == 0;
        }
        // Even successful close must not make the damaged frame usable again.
        try std.testing.expectError(error.PGErrorStack, s.query("SELECT 1", .{}));
        break :blk failure;
    };
    // The test's outer connection is raw: no managed frame remains here.
    if (after_finish) {
        try saved.close();
        try saved.close();
        pending_closed = saved.serial == 0;
    }
    return failure; // Let PostgreSQL unwind ResourceOwner state, not just errordata.
}

pub fn testSavedCloseWithPendingErrorPreservesSqlstateAndReleases() !void {
    try std.testing.expectEqual(@as(c_int, pg.SPI_OK_CONNECT), try pgzx.err.wrap(pg.SPI_connect, .{}));
    defer _ = pg.SPI_finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.saved_pending(boolean,boolean) RETURNS void AS '$libdir/pgzx_unit','pgzx_saved_pending' LANGUAGE C;
        \\CREATE TEMP TABLE saved_readonly(n integer) ON COMMIT DROP;
    , .{});
    inline for (.{ false, true }) |read_only| {
        inline for (.{ false, true }) |after_finish| {
            pending_closed = false;
            _ = try pgzx.spi.exec("DO $$ BEGIN PERFORM pg_temp.saved_pending(" ++
                (if (read_only) "true" else "false") ++ "," ++ (if (after_finish) "true" else "false") ++
                "); RAISE EXCEPTION 'expected native error'; EXCEPTION WHEN SQLSTATE '" ++
                (if (read_only) "0A000" else "22012") ++ "' THEN NULL; END $$", .{});
            try std.testing.expect(pending_closed);
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var native = try s.queryTyped(i64,
                \\SELECT count(*) FROM pg_catalog.pg_backend_memory_contexts
                \\WHERE name = 'CachedPlanSource' AND ident LIKE '/*pgzx-pending-error*/%'
            , .{});
            defer native.deinit();
            try std.testing.expectEqual(0, (try native.next()).?);
            var p = try s.prepare(Empty, "SELECT 42::int4");
            defer p.close() catch {};
            var replacement = try p.keep();
            defer replacement.close() catch {};
            var rows = try replacement.queryTyped(s, i32, .{}, .{});
            defer rows.deinit();
            try std.testing.expectEqual(42, (try rows.next()).?);
        }
    }
}

// Only native saved owners cross SQL calls; never retain an SPI session/frame.
const RegressionPlans = struct {
    lookup: pgzx.spi.SavedPlan(P),
    result: pgzx.spi.SavedPlan(Empty),
    search: pgzx.spi.SavedPlan(Empty),
    failure: pgzx.spi.SavedPlan(P),
};
var regression_plans: ?RegressionPlans = null;
var regression_cleaned = false;

fn regressionMake() !void {
    if (regression_plans != null) return error.AlreadyPrepared;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var lookup = try s.prepare(P, "SELECT v + $1 FROM pg_temp.saved_source");
    defer lookup.close() catch {};
    var saved_lookup = try lookup.keep();
    errdefer saved_lookup.close() catch {};
    var result = try s.prepare(Empty, "SELECT v FROM pg_temp.saved_result");
    defer result.close() catch {};
    var saved_result = try result.keep();
    errdefer saved_result.close() catch {};
    var search = try s.prepare(Empty, "SELECT setting::integer FROM pg_settings WHERE name = 'block_size'");
    defer search.close() catch {};
    var saved_search = try search.keep();
    errdefer saved_search.close() catch {};
    var failure = try s.prepare(P, "SELECT pg_temp.saved_fault($1)");
    defer failure.close() catch {};
    var saved_failure = try failure.keep();
    errdefer saved_failure.close() catch {};
    regression_plans = .{ .lookup = saved_lookup, .result = saved_result, .search = saved_search, .failure = saved_failure };
}

fn regressionValue(plan: anytype, params: anytype) !i32 {
    regression_cleaned = false;
    defer regression_cleaned = true;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try plan.queryTyped(s, i32, params, .{});
    defer rows.deinit();
    return (try rows.next()) orelse error.NoSavedRows;
}

fn regressionRead(n: i32) !i32 {
    const owner = if (regression_plans) |*owner| owner else return error.NoSavedPlan;
    return regressionValue(&owner.lookup, P{ .n = n });
}
fn regressionResult() !i32 {
    const owner = if (regression_plans) |*owner| owner else return error.NoSavedPlan;
    return regressionValue(&owner.result, Empty{});
}
fn regressionSearch() !i32 {
    const owner = if (regression_plans) |*owner| owner else return error.NoSavedPlan;
    return regressionValue(&owner.search, Empty{});
}
fn regressionFail(n: i32) !i32 {
    const owner = if (regression_plans) |*owner| owner else return error.NoSavedPlan;
    return regressionValue(&owner.failure, P{ .n = n });
}
fn regressionCleaned() bool {
    return regression_cleaned;
}
fn regressionClose() !void {
    if (regression_plans) |*owner| {
        defer regression_plans = null;
        var failure: ?anyerror = null;
        inline for (comptime std.meta.fieldNames(RegressionPlans)) |field| {
            @field(owner, field).close() catch |e| {
                failure = e;
            };
        }
        if (failure) |e| return e;
    }
}

comptime {
    sql.function("pgzx_saved_pending", savedPendingError);
    sql.function("pgzx_saved_busy", busyCallback);
    sql.trigger("pgzx_saved_transition", transition);
    sql.function("pgzx_saved_make", regressionMake);
    sql.function("pgzx_saved_read", regressionRead);
    sql.function("pgzx_saved_result", regressionResult);
    sql.function("pgzx_saved_search", regressionSearch);
    sql.function("pgzx_saved_fail", regressionFail);
    sql.function("pgzx_saved_cleaned", regressionCleaned);
    sql.function("pgzx_saved_close", regressionClose);
}
