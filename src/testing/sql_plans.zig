const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;

pub fn testPreparedExecLimitsEmptyAndClose() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_plan_mutation(n int, label text) ON COMMIT DROP", .{});
    var insert = try s.prepare(struct { n: i32, label: ?[]const u8 }, "INSERT INTO pgzx_plan_mutation VALUES ($1,$2)");
    defer insert.close() catch {};
    try std.testing.expectEqual(@as(isize, pg.SPI_OK_INSERT), try insert.exec(.{ .n = 1, .label = "first" }, .{}));
    try std.testing.expectEqual(@as(isize, pg.SPI_OK_INSERT), try insert.exec(.{ .n = 2, .label = null }, .{}));
    try std.testing.expectError(error.SPINotCursor, insert.cursor(.{ .n = 3, .label = "no" }, .{}));
    var select = try s.prepare(struct {}, "SELECT n FROM pgzx_plan_mutation ORDER BY n");
    defer select.close() catch {};
    var rows = try select.queryTyped(i32, .{}, .{ .limit = 1 });
    defer rows.deinit();
    try std.testing.expectEqual(1, (try rows.next()).?);
    try std.testing.expect((try rows.next()) == null);
    var cursor = try select.cursor(.{}, .{ .limit = 1 });
    defer cursor.close() catch {};
    try std.testing.expectError(error.SPIInvalidCount, cursor.fetch(0));
    try std.testing.expectError(error.SPIInvalidCount, cursor.fetch(-1));
    try std.testing.expectError(error.SPIInvalidCount, cursor.fetch(std.math.maxInt(i64)));
    var batch = try cursor.fetch(10);
    defer batch.deinit();
    try std.testing.expect(batch.next());
    try std.testing.expectEqual(1, try batch.get(i32, 1));
    try std.testing.expect(!batch.next());
    var exhausted = try cursor.fetch(10);
    defer exhausted.deinit();
    try std.testing.expect(!exhausted.next());
    try cursor.close();
    try cursor.close();
    try std.testing.expectError(error.SPIClosed, cursor.fetch(1));
    try std.testing.expectError(error.SPIInvalidCount, select.query(.{}, .{ .limit = -1 }));
    try select.close();
    try select.close();
    try std.testing.expectError(error.SPIClosed, select.query(.{}, .{}));
    try std.testing.expectError(error.SPIClosed, select.queryTyped(i32, .{}, .{}));
    try std.testing.expectError(error.SPIClosed, select.exec(.{}, .{}));
    try std.testing.expectError(error.SPIClosed, select.cursor(.{}, .{}));
    var update = try s.prepare(@Tuple(&.{ i32, i32 }), "UPDATE pgzx_plan_mutation SET n=$1 WHERE n=$2 RETURNING n");
    defer update.close() catch {};
    var changed = try update.queryTyped(i32, .{ 7, 2 }, .{});
    defer changed.deinit();
    try std.testing.expectEqual(7, (try changed.next()).?);
    try std.testing.expect((try changed.next()) == null);
}

pub fn testPreparedArraysNativeValuesAndBindValidation() !void {
    const A = sql.Array([]const u8);
    const input = try A.init(&.{ 2, 2 }, &.{ 0, -2 }, &.{ "first", null, "third", "last" });
    const json = try sql.Jsonb.parse("{\"a\":1}");
    const numeric = try sql.Numeric.parse("9007199254740993.0100");
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const Params = struct { a: ?A, label: ?[]const u8, json: sql.Jsonb, numeric: sql.Numeric, date: sql.Date, time: sql.Time, timestamp: sql.Timestamp, tz: sql.TimestampTz };
    var p = try s.prepare(Params, "SELECT $1,$2,$3 = '{\"a\":1}'::jsonb,$4::text = '9007199254740993.0100', $5 = '1999-12-31'::date,$6 = '24:00:00'::time,$7 = '1999-12-31 23:59:59.999999'::timestamp,$8 = '2000-01-01 02:00:00+02'::timestamptz");
    defer p.close() catch {};
    var params: Params = .{ .a = input, .label = "bound", .json = json, .numeric = numeric, .date = .{ .value = -1 }, .time = .{ .value = 86_400_000_000 }, .timestamp = .{ .value = -1 }, .tz = .{ .value = 0 } };
    var rows = try p.query(params, .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const read = (try rows.get(?A, 1)).?;
    try std.testing.expectEqualSlices(i32, &.{ 2, 2 }, read.dimensions);
    try std.testing.expectEqualSlices(i32, &.{ 0, -2 }, read.lower_bounds);
    try std.testing.expectEqualStrings("third", read.elements[2].?);
    try std.testing.expect(read.elements[1] == null);
    try std.testing.expectEqualStrings("bound", (try rows.get(?[]const u8, 2)).?);
    inline for (3..9) |col| try std.testing.expect(try rows.get(bool, col));
    params.a = null;
    params.label = null;
    var nulls = try p.query(params, .{});
    defer nulls.deinit();
    try std.testing.expect(nulls.next());
    try std.testing.expect((try nulls.get(?A, 1)) == null);
    try std.testing.expect((try nulls.get(?[]const u8, 2)) == null);
    params.label = "bad\x00text";
    try std.testing.expectError(error.InvalidSqlText, p.query(params, .{}));
    params.label = null;
    params.a = .{ .dimensions = &.{2}, .lower_bounds = &.{1}, .elements = &.{"short"} };
    try std.testing.expectError(error.InvalidArrayShape, p.query(params, .{}));
    params.a = .{ .dimensions = @as([*]const i32, @ptrFromInt(4))[0..1], .lower_bounds = &.{1}, .elements = &.{null}, .origin = .borrowed };
    try std.testing.expectError(error.BorrowedResult, p.query(params, .{}));
    params.a = input;
    var again = try p.query(params, .{});
    defer again.deinit();
    try std.testing.expect(again.next());
}

pub fn testCursorBatchOwnershipNestedFramesAndFinish() !void {
    const destination = pg.CurrentMemoryContext;
    const Row = struct { n: i32, label: []const u8, a: sql.Array([]const u8) };
    var retained: Row = undefined;
    const s = try pgzx.spi.connect();
    var p = try s.prepare(struct { label: []const u8 }, "SELECT n,$1,ARRAY[$1,NULL,n::text] FROM generate_series(1,4) n");
    var cursor = try p.cursor(.{ .label = "outer" }, .{});
    {
        var first = try cursor.fetch(2);
        defer first.deinit();
        try std.testing.expect(first.next());
        const borrowed = try first.getBorrowed(sql.Array([]const u8), 3);
        var second = pgzx.spi.RowsOf(Row).init(try cursor.fetch(2));
        defer second.deinit();
        retained = (try second.next()).?;
        try std.testing.expectEqual(3, retained.n);
        // Fetching a second batch must not overwrite the first one's storage.
        try std.testing.expectEqualStrings("1", borrowed.elements[2].?);
        try std.testing.expect(first.next());
        try std.testing.expectEqual(2, try first.get(i32, 1));
        {
            const child = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            try std.testing.expectError(error.SPIWrongSession, p.query(.{ .label = "wrong" }, .{}));
            try std.testing.expectError(error.SPIWrongSession, cursor.fetch(1));
            try std.testing.expectError(error.SPIWrongSession, cursor.close());
            try std.testing.expectError(error.SPIWrongSession, p.close());
            var cp = try child.prepare(struct {}, "SELECT 'child'::text");
            defer cp.close() catch {};
            var cr = try cp.queryTyped([]const u8, .{}, .{});
            defer cr.deinit();
            try std.testing.expectEqualStrings("child", (try cr.next()).?);
            try std.testing.expectEqualStrings("outer", retained.label);
        }
        try std.testing.expectEqual(s.work, pg.CurrentMemoryContext);
        try std.testing.expectEqual(4, (try second.next()).?.n);
    }
    try cursor.close();
    try p.close();
    pgzx.spi.finish();
    try std.testing.expectEqual(destination, pg.CurrentMemoryContext);
    try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(retained.label.ptr)));
    try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(retained.a.elements.ptr)));
    try std.testing.expectEqualStrings("outer", retained.a.elements[0].?);
    try std.testing.expect(retained.a.elements[1] == null);
    try std.testing.expectEqualStrings("3", retained.a.elements[2].?);
    // These are already explicitly closed; repeated close remains harmless even
    // when the frame that used to own them has gone away.
    try cursor.close();
    try p.close();
    try std.testing.expectError(error.SPIClosed, p.query(.{ .label = "late" }, .{}));
}

pub fn testSubtransactionBatchReservation() !void {
    const root = @import("root");
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const Empty = struct {};
    const select = "SELECT i FROM generate_series(1,3) i";
    var plan = try s.prepare(Empty, select);
    defer plan.close() catch {};
    var cursor = try plan.cursor(.{}, .{ .limit = 1 });
    defer cursor.close() catch {};
    var scroll_plan = try s.prepareScroll(Empty, select);
    defer scroll_plan.close() catch {};
    var scroll = try scroll_plan.cursor(.{}, .{});
    defer scroll.close() catch {};
    var hold = try s.openHold(Empty, select, .{});
    defer hold.close(s) catch {};
    var both = try s.openHoldScroll(Empty, select, .{});
    defer both.close(s) catch {};
    _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_guard(n int) ON COMMIT DROP", .{});
    const insert = "INSERT INTO pgzx_guard VALUES (1) RETURNING n";
    var write = try s.prepare(Empty, insert);
    defer write.close() catch {};

    const ctx = pg.CurrentMemoryContext;
    const owner = pg.CurrentResourceOwner;
    try pgzx.err.wrap(pg.BeginInternalSubTransaction, .{null});
    defer {
        _ = pg.MemoryContextSwitchTo(ctx);
        pg.RollbackAndReleaseCurrentSubTransaction();
        pg.CurrentResourceOwner = owner;
    }
    {
        root.pgzx_test_fail_batch_guard = true;
        defer root.pgzx_test_fail_batch_guard = false;
        try std.testing.expectError(error.OutOfMemory, cursor.fetch(1));
        try std.testing.expectError(error.OutOfMemory, scroll.fetch(.{ .forward = 1 }));
        try std.testing.expectError(error.OutOfMemory, hold.fetch(s, 1));
        try std.testing.expectError(error.OutOfMemory, both.fetch(s, .{ .forward = 1 }));
        try std.testing.expectError(error.OutOfMemory, s.query(insert, .{}));
        try std.testing.expectError(error.OutOfMemory, write.query(.{}, .{}));
    }
    var count = try s.queryTyped(i64, "SELECT count(*) FROM pgzx_guard", .{});
    defer count.deinit();
    try std.testing.expectEqual(0, (try count.next()).?);
    try expectFirst(try cursor.fetch(1));
    try expectFirst(try scroll.fetch(.{ .forward = 1 }));
    try expectFirst(try hold.fetch(s, 1));
    try expectFirst(try both.fetch(s, .{ .forward = 1 }));

    // Discarding a result, moving, and hitting the limit need no reservation.
    {
        root.pgzx_test_fail_batch_guard = true;
        defer root.pgzx_test_fail_batch_guard = false;
        var empty = try cursor.fetch(1);
        defer empty.deinit();
        try std.testing.expect(!empty.next());
        try std.testing.expectEqual(2, try scroll.move(.forward_all));
        try std.testing.expectEqual(2, try both.move(s, .forward_all));
        try std.testing.expectEqual(pg.SPI_OK_INSERT_RETURNING, try write.exec(.{}, .{}));
        var saved = try write.keep();
        defer saved.close() catch {};
        try std.testing.expectError(error.OutOfMemory, saved.query(s, .{}, .{}));
        try std.testing.expectEqual(pg.SPI_OK_INSERT_RETURNING, try saved.exec(s, .{}, .{}));
    }
    var no_rows = try s.query("UPDATE pgzx_guard SET n = 2", .{});
    defer no_rows.deinit();
    try std.testing.expect(!no_rows.next());
    var after = try s.queryTyped(i64, "SELECT count(*) FROM pgzx_guard", .{});
    defer after.deinit();
    try std.testing.expectEqual(2, (try after.next()).?);
}

fn expectFirst(batch: pgzx.spi.Rows) !void {
    var rows = batch.typed(i32);
    defer rows.deinit();
    try std.testing.expectEqual(1, (try rows.next()) orelse return error.MissingFirstRow);
}

pub fn testSubtransactionBatchLifetime() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var plan = try s.prepare(struct {}, "SELECT i FROM generate_series(1,6) i");
    defer plan.close() catch {};
    var cursor = try plan.cursor(.{}, .{});
    defer cursor.close() catch {};
    var outer = try cursor.fetch(1);
    defer outer.deinit();
    for ([_]bool{ true, false }) |abort| {
        var batch: pgzx.spi.Rows = undefined;
        var query: pgzx.spi.Rows = undefined;
        var copy: []const u8 = undefined;
        {
            const ctx = pg.CurrentMemoryContext;
            const owner = pg.CurrentResourceOwner;
            try pgzx.err.wrap(pg.BeginInternalSubTransaction, .{null});
            defer {
                _ = pg.MemoryContextSwitchTo(ctx);
                if (abort) pg.RollbackAndReleaseCurrentSubTransaction() else pg.ReleaseCurrentSubTransaction();
                pg.CurrentResourceOwner = owner;
            }
            batch = try cursor.fetch(2);
            query = try s.query("SELECT 42::int, 'kept'::text FROM generate_series(1,2)", .{});
            try std.testing.expect(query.next());
            try std.testing.expectEqualStrings("kept", try query.getBorrowed([]const u8, 2));
            copy = try query.get([]const u8, 2);
            try std.testing.expect(batch.next());
            try std.testing.expectEqual(if (abort) @as(i32, 2) else 4, try batch.get(i32, 1));
        }
        if (abort) {
            // next() only checks iterator state. Never try to decode or free a
            // stale native table if invalidation itself has regressed.
            if (query.next()) return error.QuerySurvivedRollback;
            if (batch.next()) return error.BatchSurvivedRollback;
            try std.testing.expectError(error.SPIInvalidRowIndex, batch.get(i32, 1));
            try std.testing.expectError(error.SPIInvalidRowIndex, batch.getBorrowed(i32, 1));
        } else {
            try std.testing.expect(query.next());
            try std.testing.expectEqual(42, try query.get(i32, 1));
            try std.testing.expect(batch.next());
            try std.testing.expectEqual(5, try batch.get(i32, 1));
        }
        var fresh = try s.query("SELECT 9::int", .{});
        defer fresh.deinit();
        query.deinit();
        batch.deinit();
        // Only the caller-owned copy is safe to retain across rollback.
        try std.testing.expectEqualStrings("kept", copy);
        try std.testing.expect(fresh.next());
        try std.testing.expectEqual(9, try fresh.get(i32, 1));
    }
    try std.testing.expect(outer.next());
    try std.testing.expectEqual(1, try outer.get(i32, 1));
}

pub fn testSessionFinishClosesForgottenPortalsAndRejectsStaleHandles() !void {
    const outer = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var before = try outer.queryTyped(i64, "SELECT count(*) FROM pg_cursors", .{});
    const baseline = (try before.next()).?;
    before.deinit();
    const inner = try pgzx.spi.connect();
    var p = try inner.prepare(struct {}, "SELECT 1::int4");
    var cursor = try p.cursor(.{}, .{});
    pgzx.spi.finish();
    try std.testing.expectError(error.SPIWrongSession, p.exec(.{}, .{}));
    try std.testing.expectError(error.SPIWrongSession, p.close());
    try std.testing.expectError(error.SPIWrongSession, cursor.fetch(1));
    try std.testing.expectError(error.SPIWrongSession, cursor.close());
    var after = try outer.queryTyped(i64, "SELECT count(*) FROM pg_cursors", .{});
    defer after.deinit();
    try std.testing.expectEqual(baseline, (try after.next()).?);
    // Force another procedure context allocation; stale handles stay rejected
    // even if PostgreSQL recycles its memory address.
    const next = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var other = try next.prepare(struct {}, "SELECT 2::int4");
    defer other.close() catch {};
    try std.testing.expectError(error.SPIWrongSession, p.query(.{}, .{}));
    try std.testing.expectError(error.SPIWrongSession, cursor.fetch(1));
}

pub fn testCursorIsLazyAndBindMemoryIsPerExecution() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE TEMP SEQUENCE pgzx_plan_lazy;", .{});
    var p = try s.prepare(struct {}, "SELECT nextval('pgzx_plan_lazy') FROM generate_series(1,5)");
    defer p.close() catch {};
    var cursor = try p.cursor(.{}, .{});
    defer cursor.close() catch {};
    var initial = try s.queryTyped(bool, "SELECT is_called FROM pgzx_plan_lazy", .{});
    try std.testing.expect(!(try initial.next()).?);
    initial.deinit();
    var first = try cursor.fetch(2);
    first.deinit();
    var state = try s.queryTyped(i64, "SELECT last_value FROM pgzx_plan_lazy", .{});
    try std.testing.expectEqual(2, (try state.next()).?);
    state.deinit();
    var repeated = try s.prepare(struct { text: []const u8 }, "SELECT $1");
    defer repeated.close() catch {};
    const big: [20000]u8 = @splat('z');
    var warm = try repeated.query(.{ .text = &big }, .{});
    warm.deinit();
    const before = pg.MemoryContextMemAllocated(s.work, true);
    for (0..100) |_| {
        var rows = try repeated.query(.{ .text = &big }, .{});
        try std.testing.expect(rows.next());
        try std.testing.expectEqualStrings(&big, try rows.getBorrowed([]const u8, 1));
        rows.deinit();
        var c = try repeated.cursor(.{ .text = &big }, .{});
        var batch = try c.fetch(1);
        try std.testing.expect(batch.next());
        try std.testing.expectEqualStrings(&big, try batch.getBorrowed([]const u8, 1));
        batch.deinit();
        try c.close();
        try std.testing.expectEqual(s.work, pg.CurrentMemoryContext);
    }
    const after = pg.MemoryContextMemAllocated(s.work, true);
    try std.testing.expect(after <= before + 128 * 1024);
}

pub fn testPreparedReadOnlyAndScratchBindingLifetime() !void {
    const destination = pg.CurrentMemoryContext;
    const s = try pgzx.spi.connect();
    const Params = struct { a: sql.Array([]const u8), label: ?[]const u8, json: sql.Jsonb };
    var p: pgzx.spi.Plan(Params) = undefined;
    var cursor: pgzx.spi.Cursor = undefined;
    var copied: []const u8 = undefined;
    {
        var scratch = try pgzx.mem.createTempAllocSet("plan caller scratch", .{ .parent = s.work });
        defer scratch.deinit();
        p = try s.prepare(Params, "SELECT $1,$2,$3, n FROM generate_series(1,3) n");
        var text = [_]u8{ 'f', 'i', 'r', 's', 't' };
        const params: Params = .{ .a = try sql.Array([]const u8).init(&.{2}, &.{-2}, &.{ &text, null }), .label = &text, .json = try sql.Jsonb.parse("{\"a\":1}") };
        cursor = try p.cursor(params, .{ .read_only = true });
        text[0] = 'x';
        var rows = try p.query(params, .{ .read_only = true, .limit = 1 });
        defer rows.deinit();
        try std.testing.expect(rows.next());
        copied = try rows.get([]const u8, 2);
        try std.testing.expectEqualStrings("xirst", copied);
        try std.testing.expect(!rows.next());
        try std.testing.expectEqual(scratch.context(), pg.CurrentMemoryContext);
    }
    try std.testing.expectEqual(s.work, pg.CurrentMemoryContext);
    {
        var rows = try cursor.fetch(2);
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqualStrings("first", (try rows.getBorrowed(sql.Array([]const u8), 1)).elements[0].?);
        try std.testing.expectEqualStrings("first", try rows.get([]const u8, 2));
        try std.testing.expectEqualStrings("{\"a\": 1}", try (try rows.get(sql.Jsonb, 3)).toText());
        try std.testing.expectEqual(1, try rows.get(i32, 4));
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(2, try rows.get(i32, 4));
    }
    try cursor.close();
    try p.close();
    pgzx.spi.finish();
    try std.testing.expectEqual(destination, pg.CurrentMemoryContext);
    try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(copied.ptr)));
    try std.testing.expectEqualStrings("xirst", copied);
}

pub fn testProcessedRejectsClosedManagedSession() !void {
    const caller = pg.CurrentMemoryContext;
    const closed = try pgzx.spi.connect();
    pgzx.spi.finish();
    const restored = pg.CurrentMemoryContext;
    _ = pg.MemoryContextSwitchTo(caller);
    try std.testing.expectEqual(caller, restored);
    // A negative row cannot touch tuple storage, even before the fix. Session
    // liveness must be checked first, not hidden by that unrelated row error.
    try std.testing.expectError(error.SPIClosed, closed.convProcessed(i32, -1, 1));
}

pub fn testProcessedRejectsOtherManagedFrame() !void {
    const parent = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var parent_rows = try parent.query("SELECT 11::int4", .{});
    defer parent_rows.deinit();
    var child: pgzx.spi.Session = undefined;
    {
        child = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var child_rows = try child.query("SELECT 22::int4", .{});
        defer child_rows.deinit();
        try std.testing.expectEqual(22, try child.convProcessed(i32, 0, 1));
        // Both contexts/tables are live; the red case reads the wrong scalar,
        // never data or an allocation destination from a freed context.
        try std.testing.expectError(error.SPIWrongSession, parent.convProcessed(i32, 0, 1));
    }
    try std.testing.expectEqual(11, try parent.convProcessed(i32, 0, 1));
    // Scalar decoding never uses the closed child's captured destination.
    try std.testing.expectError(error.SPIWrongSession, child.convProcessed(i32, 0, 1));
}

pub fn testNativeAndManagedFramesUseMatchingFinish() !void {
    const caller = pg.CurrentMemoryContext;
    const outer_status = pg.SPI_connect();
    const native_work = pg.CurrentMemoryContext;
    {
        const managed = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        try std.testing.expectEqual(native_work, managed.destination);
        var p = try managed.prepare(struct {}, "SELECT n FROM generate_series(1,2) n");
        defer p.close() catch {};
        var cursor = try p.cursor(.{}, .{});
        defer cursor.close() catch {};
        {
            var first = try cursor.fetch(1);
            defer first.deinit();
            try std.testing.expect(first.next());
            try std.testing.expectEqual(1, try first.get(i32, 1));
        }
        // A raw child is paired with raw finish; no managed operations run
        // while it is active, so the managed parent's portal stays untouched.
        const child_status = pg.SPI_connect();
        const child_finish = pg.SPI_finish();
        const after_child = pg.CurrentMemoryContext;
        _ = pg.MemoryContextSwitchTo(managed.work);
        try std.testing.expectEqual(@as(c_int, pg.SPI_OK_CONNECT), child_status);
        try std.testing.expectEqual(@as(c_int, pg.SPI_OK_FINISH), child_finish);
        try std.testing.expectEqual(managed.work, after_child);
        var second = try cursor.fetch(1);
        defer second.deinit();
        try std.testing.expect(second.next());
        try std.testing.expectEqual(2, try second.get(i32, 1));
    }
    const after_managed = pg.CurrentMemoryContext;
    _ = pg.MemoryContextSwitchTo(native_work);
    const outer_finish = pg.SPI_finish();
    const after_native = pg.CurrentMemoryContext;
    _ = pg.MemoryContextSwitchTo(caller);
    try std.testing.expectEqual(@as(c_int, pg.SPI_OK_CONNECT), outer_status);
    try std.testing.expectEqual(@as(c_int, pg.SPI_OK_FINISH), outer_finish);
    try std.testing.expectEqual(native_work, after_managed);
    try std.testing.expectEqual(caller, after_native);
}

pub fn testNativeFinishRestoresCallerContext() !void {
    const caller = pg.CurrentMemoryContext;
    const status = pg.SPI_connect();
    const native_work = pg.CurrentMemoryContext;
    pgzx.spi.finish();
    const restored = pg.CurrentMemoryContext;
    // In the red case restored is a freed context. Only compare its address;
    // restore the live caller immediately, before assertions or allocation.
    _ = pg.MemoryContextSwitchTo(caller);
    try std.testing.expectEqual(@as(c_int, pg.SPI_OK_CONNECT), status);
    try std.testing.expect(native_work != caller);
    try std.testing.expectEqual(caller, restored);
}

pub fn testClosedSessionAndExternallyClosedPortal() !void {
    const s = try pgzx.spi.connect();
    var p = try s.prepare(struct {}, "SELECT 777::int4");
    var cursor = try p.cursor(.{}, .{});
    _ = try pgzx.spi.exec("DO $$DECLARE x text; BEGIN SELECT name INTO STRICT x FROM pg_cursors WHERE statement = 'SELECT 777::int4'; EXECUTE format('CLOSE %I',x); END$$", .{});
    try std.testing.expectError(error.SPIClosed, cursor.fetch(1));
    try cursor.close();
    var forgotten = try p.cursor(.{}, .{});
    pgzx.spi.finish();
    try std.testing.expectError(error.SPIClosed, p.query(.{}, .{}));
    try std.testing.expectError(error.SPIClosed, p.close());
    try std.testing.expectError(error.SPIClosed, forgotten.fetch(1));
    try std.testing.expectError(error.SPIClosed, forgotten.close());
    try std.testing.expectError(error.SPIClosed, s.prepare(struct {}, "SELECT 1"));
    try std.testing.expectError(error.SPIClosed, s.query("SELECT 1", .{}));
}

pub fn testReplacedPortalDoesNotBelongToStaleCursor() !void {
    // SQL can reuse the name immediately, and PostgreSQL can reuse the address.
    // Neither fetching nor cleanup of the old handle may touch the new portal.
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    for ([_]bool{ true, false }) |explicit_close| {
        {
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var p = try s.prepare(struct {}, "SELECT 777::int4");
            defer p.close() catch {};
            var cursor = try p.cursor(.{}, .{});
            _ = try pgzx.spi.exec(
                \\DO $$ DECLARE x text; BEGIN
                \\  SELECT name INTO STRICT x FROM pg_cursors WHERE statement = 'SELECT 777::int4';
                \\  EXECUTE format('CLOSE %I', x);
                \\  EXECUTE format('DECLARE %I NO SCROLL CURSOR FOR SELECT 888::int4', x);
                \\END $$;
            , .{});
            if (explicit_close) {
                try std.testing.expectError(error.SPIClosed, cursor.fetch(1));
                try cursor.close();
                try cursor.close();
            }
        }
        // Both explicit close and implicit finish must leave the first row intact.
        _ = try pgzx.spi.exec(
            \\DO $$ DECLARE x text; n integer; BEGIN
            \\  SELECT name INTO STRICT x FROM pg_cursors WHERE statement LIKE 'DECLARE % FOR SELECT 888::int4';
            \\  EXECUTE format('FETCH NEXT FROM %I', x) INTO STRICT n;
            \\  IF n IS DISTINCT FROM 888 THEN RAISE EXCEPTION 'wrong replacement row'; END IF;
            \\  EXECUTE format('CLOSE %I', x);
            \\END $$;
        , .{});
    }
}

var error_cleaned = false;
var error_close_inert = false;

fn cleaned() bool {
    return error_cleaned and error_close_inert;
}

fn raise(mode: i32) !void {
    error_cleaned = false;
    defer error_cleaned = true;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var sentinel = try s.prepare(struct {}, "SELECT 'held'::text");
    defer sentinel.close() catch {};
    var held = try sentinel.cursor(.{}, .{});
    // A close after ANY err.wrap failure must refuse backend work, including
    // errors originating outside SPI. Observe the actual cleanup result.
    defer {
        error_close_inert = false;
        held.close() catch |cause| {
            error_close_inert = cause == error.PGErrorStack;
        };
    }
    switch (mode) {
        0 => {
            _ = try s.prepare(struct {}, "SELECT FROM");
        },
        1, 2 => {
            var p = try s.prepare(struct { divisor: i32 }, "SELECT n/$1 FROM generate_series(1,3) n");
            defer p.close() catch {};
            if (mode == 1) {
                var rows = try p.query(.{ .divisor = 0 }, .{});
                rows.deinit();
            } else {
                var c = try p.cursor(.{ .divisor = 0 }, .{});
                defer c.close() catch {};
                var rows = try c.fetch(1);
                rows.deinit();
            }
        },
        3, 4 => {
            var p = try s.prepare(struct { n: i32 }, "INSERT INTO pgzx_plan_errors VALUES ($1) RETURNING n");
            defer p.close() catch {};
            if (mode == 3) {
                _ = try p.exec(.{ .n = 1 }, .{ .read_only = true });
            } else {
                var c = try p.cursor(.{ .n = 1 }, .{ .read_only = true });
                try c.close();
            }
        },
        5 => {
            var p = try s.prepare(struct { date: sql.Date }, "SELECT $1");
            defer p.close() catch {};
            var rows = try p.query(.{ .date = .{ .value = -2451546 } }, .{});
            rows.deinit();
        },
        6 => {
            var rows = try s.query("SELECT 1/0", .{});
            rows.deinit();
        },
        7 => {
            _ = try s.prepare(struct {}, "SELECT * FROM pgzx_plan_does_not_exist");
        },
        8 => {
            _ = try sql.Numeric.parse("not numeric");
        },
        else => return error.BadMode,
    }
    return error.ExpectedBackendError;
}

fn nested(n: i32) ![]const u8 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(struct { n: i32 }, "SELECT 'nested:' || $1::text");
    defer p.close() catch {};
    var rows = try p.queryTyped([]const u8, .{ .n = n }, .{});
    defer rows.deinit();
    return (try rows.next()) orelse error.MissingNestedRow;
}

fn runOuter() ![]const u8 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(struct {}, "SELECT pgzx_plans_nested(n) FROM generate_series(1,3) n");
    defer p.close() catch {};
    var c = try p.cursor(.{}, .{});
    defer c.close() catch {};
    {
        var rows = pgzx.spi.RowsOf([]const u8).init(try c.fetch(2));
        defer rows.deinit();
        try std.testing.expectEqualStrings("nested:1", (try rows.next()).?);
        try std.testing.expectEqualStrings("nested:2", (try rows.next()).?);
        try std.testing.expect((try rows.next()) == null);
    }
    var rows = pgzx.spi.RowsOf([]const u8).init(try c.fetch(2));
    defer rows.deinit();
    return (try rows.next()) orelse error.MissingNestedRow;
}

fn nativeRecovery() !i32 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(struct {}, "SELECT pgzx_plans_recover()");
    defer p.close() catch {};
    for (0..2) |_| {
        var rows = try p.queryTyped(i32, .{}, .{});
        defer rows.deinit();
        try std.testing.expectEqual(9, (try rows.next()).?);
    }
    var c = try p.cursor(.{}, .{});
    defer c.close() catch {};
    var rows = pgzx.spi.RowsOf(i32).init(try c.fetch(1));
    defer rows.deinit();
    return (try rows.next()) orelse error.MissingRecoveredRow;
}

comptime {
    sql.function("pgzx_plans_recovered", nativeRecovery);
    sql.function("pgzx_plans_raise", raise);
    sql.function("pgzx_plans_cleaned", cleaned);
    sql.function("pgzx_plans_nested", nested);
    sql.function("pgzx_plans_outer", runOuter);
}

pub fn testPreparedRepeatedBindingsAndCursorBatches() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(struct { start: i32, label: ?[]const u8 }, "SELECT n, $2::text FROM generate_series($1, 5) n");
    defer p.close() catch {};
    const Row = struct { n: i32, label: ?[]const u8 };
    inline for (.{ .{ 4, @as(?[]const u8, "first") }, .{ 5, @as(?[]const u8, null) } }) |input| {
        var rows = try p.queryTyped(Row, .{ .start = input[0], .label = input[1] }, .{});
        defer rows.deinit();
        var n: i32 = input[0];
        while (try rows.next()) |row| : (n += 1) {
            try std.testing.expectEqual(n, row.n);
            if (input[1]) |label| try std.testing.expectEqualStrings(label, row.label.?) else try std.testing.expect(row.label == null);
        }
        try std.testing.expectEqual(6, n);
    }
    var cursor = try p.cursor(.{ .start = 1, .label = "cursor" }, .{});
    defer cursor.close() catch {};
    var n: i32 = 1;
    for ([_]usize{ 2, 2, 1, 0 }) |want| {
        var rows = try cursor.fetch(2);
        defer rows.deinit();
        var count: usize = 0;
        while (rows.next()) : (count += 1) {
            try std.testing.expectEqual(n, try rows.get(i32, 1));
            try std.testing.expectEqualStrings("cursor", try rows.getBorrowed([]const u8, 2));
            n += 1;
        }
        try std.testing.expectEqual(want, count);
    }
    try std.testing.expectEqual(6, n);
}
