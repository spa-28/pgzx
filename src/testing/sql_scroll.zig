const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const P = struct { n: i32 };
const series = "SELECT i FROM generate_series(1,$1) i ORDER BY i";

fn expectBatch(c: *pgzx.spi.ScrollCursor, direction: pgzx.spi.CursorDirection, expected: []const i32) !void {
    var rows = (try c.fetch(direction)).typed(i32);
    defer rows.deinit();
    for (expected) |n| try std.testing.expectEqual(n, (try rows.next()) orelse return error.MissingScrollRow);
    try std.testing.expect((try rows.next()) == null);
}

pub fn testScrollBackwardAfterAbsoluteMove() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(struct { n: i32 }, "SELECT i FROM generate_series(1,$1) i ORDER BY i");
    defer p.close() catch {};
    var c = try p.cursor(.{ .n = 4 }, .{ .read_only = true });
    defer c.close() catch {};
    try std.testing.expectEqual(1, try c.move(.{ .absolute = 3 }));
    var batch = (try c.fetch(.{ .backward = 2 })).typed(i32);
    defer batch.deinit();
    try std.testing.expectEqual(2, (try batch.next()) orelse return error.MissingScrollRow);
    try std.testing.expectEqual(1, (try batch.next()) orelse return error.MissingScrollRow);
    try std.testing.expect((try batch.next()) == null);
}

pub fn testScrollFetchDirectionsAndBoundaries() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(P, series);
    defer p.close() catch {};
    var c = try p.cursor(.{ .n = 4 }, .{});
    defer c.close() catch {};
    const Step = struct { direction: pgzx.spi.CursorDirection, rows: []const i32 };
    const steps = [_]Step{
        .{ .direction = .{ .forward = 0 }, .rows = &.{} }, // before first
        .{ .direction = .{ .forward = 2 }, .rows = &.{ 1, 2 } },
        .{ .direction = .{ .backward = 0 }, .rows = &.{2} },
        .{ .direction = .{ .relative = 0 }, .rows = &.{2} },
        .{ .direction = .{ .relative = -1 }, .rows = &.{1} },
        .{ .direction = .{ .absolute = -1 }, .rows = &.{4} },
        .{ .direction = .{ .absolute = 1 }, .rows = &.{1} },
        .{ .direction = .{ .absolute = 0 }, .rows = &.{} },
        .{ .direction = .{ .forward = 4 }, .rows = &.{ 1, 2, 3, 4 } }, // exact end is on row 4
        .{ .direction = .{ .relative = 0 }, .rows = &.{4} },
        .{ .direction = .{ .forward = 1 }, .rows = &.{} }, // now past end
        .{ .direction = .{ .relative = 0 }, .rows = &.{} },
        .{ .direction = .{ .backward = 2 }, .rows = &.{ 4, 3 } },
        .{ .direction = .forward_all, .rows = &.{4} },
        .{ .direction = .backward_all, .rows = &.{ 4, 3, 2, 1 } },
        .{ .direction = .{ .relative = 0 }, .rows = &.{} },
        .{ .direction = .{ .relative = 2 }, .rows = &.{2} },
        .{ .direction = .{ .absolute = -2 }, .rows = &.{3} },
        .{ .direction = .{ .backward = 4 }, .rows = &.{ 2, 1 } }, // partial, before first
        .{ .direction = .{ .backward = 0 }, .rows = &.{} },
        .{ .direction = .forward_all, .rows = &.{ 1, 2, 3, 4 } },
        .{ .direction = .{ .forward = 0 }, .rows = &.{} },
    };
    for (steps) |step| try expectBatch(&c, step.direction, step.rows);
}

pub fn testScrollMoveCountsAndCurrentRow() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(P, series);
    defer p.close() catch {};
    var c = try p.cursor(.{ .n = 4 }, .{});
    defer c.close() catch {};
    const Step = struct { direction: pgzx.spi.CursorDirection, count: u64, row: []const i32 };
    const steps = [_]Step{
        .{ .direction = .{ .relative = 0 }, .count = 0, .row = &.{} },
        .{ .direction = .{ .forward = 2 }, .count = 2, .row = &.{2} },
        .{ .direction = .{ .forward = 0 }, .count = 1, .row = &.{2} },
        .{ .direction = .{ .backward = 0 }, .count = 1, .row = &.{2} },
        .{ .direction = .{ .relative = 0 }, .count = 1, .row = &.{2} },
        .{ .direction = .{ .absolute = 3 }, .count = 1, .row = &.{3} },
        .{ .direction = .{ .relative = -2 }, .count = 1, .row = &.{1} },
        .{ .direction = .{ .relative = 2 }, .count = 1, .row = &.{3} },
        .{ .direction = .{ .absolute = -1 }, .count = 1, .row = &.{4} },
        .{ .direction = .{ .absolute = 1 }, .count = 1, .row = &.{1} },
        .{ .direction = .{ .absolute = 0 }, .count = 0, .row = &.{} },
        .{ .direction = .{ .forward = 4 }, .count = 4, .row = &.{4} },
        .{ .direction = .{ .forward = 1 }, .count = 0, .row = &.{} },
        .{ .direction = .{ .forward = 0 }, .count = 0, .row = &.{} },
        .{ .direction = .{ .backward = 2 }, .count = 2, .row = &.{3} },
        .{ .direction = .backward_all, .count = 2, .row = &.{} },
        .{ .direction = .{ .backward = 0 }, .count = 0, .row = &.{} },
        .{ .direction = .forward_all, .count = 4, .row = &.{} },
        .{ .direction = .backward_all, .count = 4, .row = &.{} },
        .{ .direction = .{ .absolute = 99 }, .count = 0, .row = &.{} },
        .{ .direction = .{ .absolute = -99 }, .count = 0, .row = &.{} },
    };
    for (steps) |step| {
        try std.testing.expectEqual(step.count, try c.move(step.direction));
        try std.testing.expect(pg.SPI_tuptable == null); // MOVE never allocates a batch
        try expectBatch(&c, .{ .relative = 0 }, step.row);
    }
}

pub fn testScrollCountValidationAndExtremeOffsetsPreserveContext() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(P, series);
    defer p.close() catch {};
    var c = try p.cursor(.{ .n = 4 }, .{});
    defer c.close() catch {};
    var scratch = try pgzx.mem.createTempAllocSet("scroll caller", .{ .parent = s.work });
    defer scratch.deinit();
    try std.testing.expectEqual(1, try c.move(.{ .absolute = 3 }));
    const invalid = [_]pgzx.spi.CursorDirection{
        .{ .forward = std.math.maxInt(c_long) },
        .{ .backward = std.math.maxInt(c_long) },
        .{ .forward = std.math.maxInt(u64) },
        .{ .backward = std.math.maxInt(u64) },
        .{ .absolute = std.math.minInt(c_long) },
        .{ .relative = std.math.minInt(c_long) },
    };
    for (invalid) |direction| {
        try std.testing.expectError(error.SPIInvalidCount, c.fetch(direction));
        try std.testing.expectError(error.SPIInvalidCount, c.move(direction));
        try std.testing.expectEqual(scratch.context(), pg.CurrentMemoryContext);
        try expectBatch(&c, .{ .relative = 0 }, &.{3});
    }
    const max = std.math.maxInt(c_long);
    try expectBatch(&c, .{ .absolute = max }, &.{});
    try expectBatch(&c, .{ .absolute = -max }, &.{});
    try expectBatch(&c, .{ .relative = max }, &.{});
    try expectBatch(&c, .{ .relative = -max }, &.{});
    try expectBatch(&c, .{ .forward = max - 1 }, &.{ 1, 2, 3, 4 });
    try expectBatch(&c, .{ .backward = max - 1 }, &.{ 4, 3, 2, 1 });
    try std.testing.expectEqual(0, try c.move(.{ .absolute = max }));
    try std.testing.expectEqual(0, try c.move(.{ .absolute = -max }));
    try std.testing.expectEqual(0, try c.move(.{ .relative = max }));
    try std.testing.expectEqual(0, try c.move(.{ .relative = -max }));
    try std.testing.expectEqual(4, try c.move(.{ .forward = max - 1 }));
    try std.testing.expectEqual(4, try c.move(.{ .backward = max - 1 }));
    try std.testing.expectEqual(scratch.context(), pg.CurrentMemoryContext);
}

pub fn testScrollEmptySingletonAndPlannerBackwardSupport() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(P, series);
    defer p.close() catch {};
    var empty = try p.cursor(.{ .n = 0 }, .{});
    defer empty.close() catch {};
    for ([_]pgzx.spi.CursorDirection{ .forward_all, .backward_all, .{ .forward = 0 }, .{ .backward = 0 }, .{ .absolute = 1 }, .{ .absolute = -1 }, .{ .relative = 0 } }) |direction| {
        try expectBatch(&empty, direction, &.{});
        try std.testing.expectEqual(0, try empty.move(direction));
    }
    var one = try p.cursor(.{ .n = 1 }, .{});
    defer one.close() catch {};
    try expectBatch(&one, .{ .forward = 1 }, &.{1});
    try std.testing.expectEqual(1, try one.move(.{ .relative = 0 }));
    try expectBatch(&one, .{ .forward = 1 }, &.{});
    try expectBatch(&one, .{ .backward = 1 }, &.{1});
    try expectBatch(&one, .{ .backward = 1 }, &.{});
    try expectBatch(&one, .{ .absolute = -1 }, &.{1});
    var grouped = try s.prepareScroll(struct {}, "SELECT (i % 2)::integer FROM generate_series(1,4) i GROUP BY i % 2 ORDER BY i % 2");
    defer grouped.close() catch {};
    var c = try grouped.cursor(.{}, .{});
    defer c.close() catch {};
    try expectBatch(&c, .forward_all, &.{ 0, 1 });
    try expectBatch(&c, .backward_all, &.{ 1, 0 });
}

pub fn testScrollFlagsAndIndependentTypedBatches() !void {
    const destination = pg.CurrentMemoryContext;
    const A = pgzx.sql.Array([]const u8);
    const Row = struct { n: i32, label: ?[]const u8, a: ?A };
    var copied: Row = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var ordinary = try s.prepare(struct {}, "SELECT 50501::integer");
        defer ordinary.close() catch {};
        var forward = try ordinary.cursor(.{}, .{});
        defer forward.close() catch {};
        var p = try s.prepareScroll(struct { label: ?[]const u8, a: ?A }, "SELECT i,$1,$2 FROM generate_series(1,3) i ORDER BY i");
        defer p.close() catch {};
        var c = try p.cursor(.{ .label = "copied", .a = try A.init(&.{2}, &.{-2}, &.{ "array", null }) }, .{ .read_only = true });
        defer c.close() catch {};
        var flags = try s.queryTyped(bool,
            \\SELECT (SELECT NOT is_scrollable FROM pg_cursors WHERE statement = 'SELECT 50501::integer')
            \\   AND (SELECT is_scrollable FROM pg_cursors WHERE statement = 'SELECT i,$1,$2 FROM generate_series(1,3) i ORDER BY i')
        , .{});
        defer flags.deinit();
        try std.testing.expect((try flags.next()).?);
        var first = try c.fetch(.{ .forward = 1 });
        defer first.deinit();
        try std.testing.expect(first.next());
        const borrowed = try first.getBorrowed(A, 3);
        try std.testing.expectEqual(1, try c.move(.{ .absolute = -1 }));
        var last = (try c.fetch(.{ .relative = 0 })).typed(Row);
        defer last.deinit();
        copied = (try last.next()).?;
        try std.testing.expectEqual(3, copied.n);
        try std.testing.expectEqualStrings("array", borrowed.elements[0].?);
        try std.testing.expect(borrowed.elements[1] == null);
        try std.testing.expectEqual(1, try first.get(i32, 1));
        var nulls = try p.cursor(.{ .label = null, .a = null }, .{});
        defer nulls.close() catch {};
        var nullable = (try nulls.fetch(.{ .absolute = 1 })).typed(Row);
        defer nullable.deinit();
        const null_row = (try nullable.next()).?;
        try std.testing.expectEqual(1, null_row.n);
        try std.testing.expect(null_row.label == null and null_row.a == null);
        var scalar = try s.prepareScroll(struct {}, "SELECT NULL::integer");
        defer scalar.close() catch {};
        var sc = try scalar.cursor(.{}, .{});
        defer sc.close() catch {};
        var ns = (try sc.fetch(.{ .forward = 1 })).typed(?i32);
        defer ns.deinit();
        const value = try ns.next();
        try std.testing.expect(value != null);
        try std.testing.expect(value.? == null);
        try std.testing.expect((try ns.next()) == null);
        try p.close();
        try c.close();
        try std.testing.expectEqualStrings("copied", try first.getBorrowed([]const u8, 2));
        try std.testing.expectEqualStrings("copied", copied.label.?);
    }
    try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(copied.label.?.ptr)));
    try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(copied.a.?.elements.ptr)));
    try std.testing.expectEqualStrings("array", copied.a.?.elements[0].?);
}

pub fn testScrollSavedTransferAliasesAndLivePortalsAfterClose() !void {
    var stale_local: pgzx.spi.ScrollPlan(P) = undefined;
    var saved = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var p = try s.prepareScroll(P, series);
        defer p.close() catch {};
        var local = try p.cursor(.{ .n = 4 }, .{});
        defer local.close() catch {};
        stale_local = p;
        const kept = try p.keep();
        try std.testing.expectError(error.SPIClosed, p.keep());
        try std.testing.expectError(error.SPIClosed, stale_local.cursor(.{ .n = 1 }, .{}));
        try stale_local.close();
        try expectBatch(&local, .{ .absolute = -1 }, &.{4});
        break :blk kept;
    };
    defer saved.close() catch {};
    var alias = saved;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try std.testing.expectError(error.SPIWrongSession, stale_local.keep());
    var c = try saved.cursor(s, .{ .n = 4 }, .{});
    defer c.close() catch {};
    var independent = try saved.cursor(s, .{ .n = 2 }, .{});
    defer independent.close() catch {};
    try saved.close();
    try saved.close();
    try alias.close();
    var replacement_local = try s.prepareScroll(P, series);
    defer replacement_local.close() catch {};
    var replacement = try replacement_local.keep();
    defer replacement.close() catch {};
    try std.testing.expectError(error.SPIClosed, alias.cursor(s, .{ .n = 1 }, .{}));
    try alias.close();
    try expectBatch(&c, .{ .absolute = 3 }, &.{3});
    try expectBatch(&independent, .forward_all, &.{ 1, 2 });
    try expectBatch(&c, .{ .backward = 1 }, &.{2});
    var next = try replacement.cursor(s, .{ .n = 1 }, .{});
    defer next.close() catch {};
    try expectBatch(&next, .forward_all, &.{1});
    var local = try s.prepareScroll(P, series);
    var lc = try local.cursor(.{ .n = 2 }, .{});
    defer lc.close() catch {};
    try local.close();
    try local.close();
    try expectBatch(&lc, .backward_all, &.{});
    try expectBatch(&lc, .forward_all, &.{ 1, 2 });
    try lc.close();
    try lc.close();
    try std.testing.expectError(error.SPIClosed, lc.fetch(.forward_all));
    try std.testing.expectError(error.SPIClosed, lc.move(.backward_all));
}

pub fn testScrollWrongFinishedFramesAndForgottenPortals() !void {
    const outer = try pgzx.spi.connect();
    var baseline = try outer.queryTyped(i64, "SELECT count(*) FROM pg_cursors", .{});
    const count = (try baseline.next()).?;
    baseline.deinit();
    const inner = try pgzx.spi.connect();
    var p = try inner.prepareScroll(P, series);
    var c = try p.cursor(.{ .n = 3 }, .{});
    var saved = try p.keep();
    defer saved.close() catch {};
    var local = try inner.prepareScroll(P, series);
    {
        const child = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        try std.testing.expectError(error.SPIWrongSession, c.fetch(.forward_all));
        try std.testing.expectError(error.SPIWrongSession, c.move(.backward_all));
        try std.testing.expectError(error.SPIWrongSession, c.close());
        try std.testing.expectError(error.SPIWrongSession, saved.cursor(inner, .{ .n = 1 }, .{}));
        try std.testing.expectError(error.SPIWrongSession, local.keep());
        try std.testing.expectError(error.SPIWrongSession, local.cursor(.{ .n = 1 }, .{}));
        try std.testing.expectError(error.SPIWrongSession, local.close());
        var cc = try saved.cursor(child, .{ .n = 1 }, .{});
        defer cc.close() catch {};
        try expectBatch(&cc, .forward_all, &.{1});
    }
    try local.close();
    pgzx.spi.finish(); // forgotten c must be closed before its links are freed
    try std.testing.expectError(error.SPIWrongSession, c.fetch(.forward_all));
    try std.testing.expectError(error.SPIWrongSession, c.move(.backward_all));
    try std.testing.expectError(error.SPIWrongSession, c.close());
    try std.testing.expectError(error.SPIWrongSession, saved.cursor(inner, .{ .n = 1 }, .{}));
    var after = try outer.queryTyped(i64, "SELECT count(*) FROM pg_cursors", .{});
    try std.testing.expectEqual(count, (try after.next()).?);
    after.deinit();
    pgzx.spi.finish();
    try std.testing.expectError(error.SPIClosed, c.fetch(.forward_all));
    try std.testing.expectError(error.SPIClosed, c.move(.backward_all));
    try std.testing.expectError(error.SPIClosed, c.close());
    try std.testing.expectError(error.SPIClosed, saved.cursor(inner, .{ .n = 1 }, .{}));
}

pub fn testScrollRejectsEmbeddedNulBeforePlanningOrExecution() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const sql = "SELECT 42::int\x00 WHERE false";
    try std.testing.expectError(error.InvalidSqlText, s.prepareScroll(struct {}, sql));
    try std.testing.expectError(error.InvalidSqlText, s.prepare(struct {}, sql));
    try std.testing.expectError(error.InvalidSqlText, s.query(sql, .{}));
    try std.testing.expectError(error.InvalidSqlText, s.queryTyped(i32, sql, .{}));
    try std.testing.expectError(error.InvalidSqlText, pgzx.spi.exec("SELECT $1\x00 WHERE false", .{ .args = .{
        .types = &.{pg.INT4OID},
        .values = &.{.{ .value = 42, .isnull = false }},
    } }));
    var rows = try s.queryTyped(i32, "SELECT 42", .{});
    defer rows.deinit();
    try std.testing.expectEqual(42, (try rows.next()).?);
}

fn checkClosing(s: pgzx.spi.Session, c: anytype, external: bool) !void {
    const Hook = struct {
        var cursor: @TypeOf(c) = undefined;
        var previous: pg.ExecutorFinish_hook_type = null;
        var result: anyerror!void = error.FinishNotCalled;

        fn finish(desc: [*c]pg.QueryDesc) callconv(.c) void {
            pg.ExecutorFinish_hook = previous;
            result = reenter();
            if (previous) |hook| hook(desc) else pg.standard_ExecutorFinish(desc);
        }

        fn reenter() !void {
            // Even without the guard, invalid counts cannot enter the executor.
            if (@TypeOf(cursor) == *pgzx.spi.ScrollCursor) {
                try std.testing.expectError(error.SPIPlanBusy, cursor.move(.{ .forward = std.math.maxInt(u64) }));
                try std.testing.expectError(error.SPIPlanBusy, cursor.fetch(.forward_all));
            } else {
                try std.testing.expectError(error.SPIPlanBusy, cursor.fetch(0));
                try std.testing.expectError(error.SPIPlanBusy, cursor.fetch(1));
            }
            try std.testing.expectError(error.SPIPlanBusy, cursor.close());
        }
    };
    const close = if (external) blk: {
        var names = try s.queryTyped([]const u8, "SELECT quote_ident(name) FROM pg_cursors WHERE statement = 'SELECT 50507::integer'", .{});
        defer names.deinit();
        break :blk try std.fmt.allocPrintSentinel(pgzx.mem.PGCurrentContextAllocator, "CLOSE {s}", .{(try names.next()).?}, 0);
    } else null;
    Hook.cursor = c;
    Hook.result = error.FinishNotCalled;
    Hook.previous = pg.ExecutorFinish_hook;
    pg.ExecutorFinish_hook = Hook.finish;
    defer pg.ExecutorFinish_hook = Hook.previous;
    if (close) |query| {
        _ = try pgzx.spi.exec(query, .{});
    } else try c.close();
    try Hook.result;
    try c.close();
}

pub fn testScrollAndForwardRejectReentryDuringClose() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    for ([_]bool{ false, true }) |external| {
        inline for (.{ pgzx.spi.Session.prepareScroll, pgzx.spi.Session.prepare }) |prepare| {
            var p = try prepare(s, struct {}, "SELECT 50507::integer");
            defer p.close() catch {};
            var local = try p.cursor(.{}, .{});
            try checkClosing(s, &local, external);
            var saved = try p.keep();
            defer saved.close() catch {};
            var retained = try saved.cursor(s, .{}, .{});
            try checkClosing(s, &retained, external);
        }
    }
}

pub fn testScrollFinishAfterCaughtExternalCloseError() !void {
    try caughtClose(.same);
}

pub fn testScrollFinishAfterChildCloseError() !void {
    try caughtClose(.child);
}

pub fn testScrollFinishAfterNavigationCloseError() !void {
    try caughtClose(.fetch);
    try caughtClose(.move);
}

fn caughtClose(path: enum { same, child, fetch, move }) !void {
    const Hook = struct {
        var previous: pg.ExecutorFinish_hook_type = null;
        fn fail(_: [*c]pg.QueryDesc) callconv(.c) void {
            pg.ExecutorFinish_hook = previous;
            pgzx.elog.ereport(@src(), .Error, .{ pgzx.elog.errcode(pg.ERRCODE_RAISE_EXCEPTION), pgzx.elog.errmsg("scroll finish error", .{}) });
        }
    };
    const outer = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    for ([_]bool{ true, false }) |explicit| {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var p = try s.prepareScroll(struct {}, "SELECT 50508::integer");
        defer p.close() catch {};
        var c = try p.cursor(.{}, .{});
        var names = try s.queryTyped([]const u8, "SELECT quote_ident(name) FROM pg_cursors WHERE statement = 'SELECT 50508::integer'", .{});
        defer names.deinit();
        const name = (try names.next()) orelse return error.MissingCursor;
        const block =
            \\BEGIN EXECUTE 'CLOSE {s}'; RAISE EXCEPTION 'expected failure';
            \\EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'scroll finish error' THEN RAISE; END IF;
        ;
        const allocator = pgzx.mem.PGCurrentContextAllocator;
        Hook.previous = pg.ExecutorFinish_hook;
        defer pg.ExecutorFinish_hook = Hook.previous;
        switch (path) {
            .same, .child => {
                const sql = try std.fmt.allocPrintSentinel(allocator, "DO $$ " ++ block ++ " END $$", .{name}, 0);
                if (path == .child) _ = try pgzx.spi.connect();
                defer if (path == .child) pgzx.spi.finish();
                pg.ExecutorFinish_hook = Hook.fail;
                _ = try pgzx.spi.exec(sql, .{});
            },
            .fetch, .move => {
                const sql = try std.fmt.allocPrintSentinel(allocator, "CREATE FUNCTION pg_temp.pgzx_scroll_close() RETURNS integer LANGUAGE plpgsql AS $$ " ++ block ++ " RETURN 42; END $$", .{name}, 0);
                _ = try pgzx.spi.exec(sql, .{});
                var driver = try s.prepareScroll(struct {}, "SELECT * FROM pg_temp.pgzx_scroll_close()");
                defer driver.close() catch {};
                var other = try driver.cursor(.{}, .{});
                defer other.close() catch {};
                pg.ExecutorFinish_hook = Hook.fail;
                errdefer pg.ExecutorFinish_hook = Hook.previous;
                if (path == .fetch) {
                    try expectBatch(&other, .forward_all, &.{42});
                } else {
                    try std.testing.expectEqual(1, try other.move(.forward_all));
                }
                try std.testing.expect(pg.ExecutorFinish_hook == Hook.previous);
            },
        }
        try std.testing.expect(pg.ExecutorFinish_hook == Hook.previous);
        if (path == .fetch or path == .move) _ = try pgzx.spi.exec("DROP FUNCTION pg_temp.pgzx_scroll_close()", .{});
        // The caught CLOSE left a failed portal, not a usable cursor.
        try std.testing.expectError(error.SPIClosed, c.move(.forward_all));
        try std.testing.expectError(error.SPIClosed, c.fetch(.forward_all));
        try std.testing.expectError(error.SPIClosed, c.inner.fetch(1));
        if (explicit) {
            try c.close();
            try std.testing.expectError(error.SPIClosed, c.move(.forward_all));
        }
    }
    var rows = try outer.queryTyped(bool, "SELECT NOT EXISTS (SELECT FROM pg_cursors WHERE statement = 'SELECT 50508::integer')", .{});
    defer rows.deinit();
    try std.testing.expect((try rows.next()).?);
}

pub fn testScrollRejectsReentryDuringNativeFinish() !void {
    const Probe = struct {
        session: pgzx.spi.Session,
        result: anyerror!void = error.ResetNotCalled,

        fn onReset(arg: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(arg.?));
            self.result = self.check();
        }

        fn check(self: *@This()) !void {
            // No SQL even if the teardown guard is missing.
            try std.testing.expectError(error.SPIPlanBusy, self.session.prepareScroll(struct {}, "SELECT 1\x00"));
            try std.testing.expectError(error.SPIPlanBusy, pgzx.spi.exec("SELECT 1\x00", .{}));
        }
    };
    var probe = Probe{ .session = try pgzx.spi.connect() };
    var reset = pg.MemoryContextCallback{ .func = Probe.onReset, .arg = &probe };
    pg.MemoryContextRegisterResetCallback(probe.session.work, &reset);
    pgzx.spi.finish();
    try probe.result;
}

pub fn testScrollExternalCloseAndReplacementAreInert() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    for ([_]bool{ true, false }) |explicit_close| {
        {
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var p = try s.prepareScroll(struct {}, "SELECT 50502::integer");
            defer p.close() catch {};
            var c = try p.cursor(.{}, .{});
            _ = try pgzx.spi.exec(
                \\DO $$ DECLARE x text; BEGIN
                \\  SELECT name INTO STRICT x FROM pg_cursors WHERE statement = 'SELECT 50502::integer';
                \\  EXECUTE format('CLOSE %I', x);
                \\END $$;
            , .{});
            try std.testing.expectError(error.SPIClosed, c.fetch(.forward_all));
            try std.testing.expectError(error.SPIClosed, c.move(.backward_all));
            var replacement = try p.cursor(.{}, .{});
            // Reuse the original portal's SQL name, not merely a new Zig handle.
            _ = try pgzx.spi.exec(
                \\DO $$ DECLARE x text; BEGIN
                \\  SELECT name INTO STRICT x FROM pg_cursors WHERE statement = 'SELECT 50502::integer';
                \\  EXECUTE format('CLOSE %I', x);
                \\  EXECUTE format('DECLARE %I SCROLL CURSOR FOR SELECT 50503::integer', x);
                \\END $$;
            , .{});
            try std.testing.expectError(error.SPIClosed, replacement.fetch(.forward_all));
            try std.testing.expectError(error.SPIClosed, replacement.move(.backward_all));
            if (explicit_close) {
                try c.close();
                try c.close();
                try replacement.close();
                try replacement.close();
            }
        }
        _ = try pgzx.spi.exec(
            \\DO $$ DECLARE x text; n integer; BEGIN
            \\  SELECT name INTO STRICT x FROM pg_cursors WHERE statement LIKE 'DECLARE % FOR SELECT 50503::integer';
            \\  EXECUTE format('FETCH NEXT FROM %I', x) INTO STRICT n;
            \\  IF n IS DISTINCT FROM 50503 THEN RAISE EXCEPTION 'wrong replacement row'; END IF;
            \\  EXECUTE format('CLOSE %I', x);
            \\END $$;
        , .{});
    }
}

pub fn testScrollRepeatedCleanupHasBoundedMemory() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var before: usize = 0;
    for (0..220) |i| {
        var p = try s.prepareScroll(P, series);
        defer p.close() catch {};
        var saved = try p.keep();
        defer saved.close() catch {};
        var c = try saved.cursor(s, .{ .n = 4 }, .{});
        defer c.close() catch {};
        try expectBatch(&c, .forward_all, &.{ 1, 2, 3, 4 });
        try std.testing.expectEqual(4, try c.move(.backward_all));
        try expectBatch(&c, .{ .absolute = -1 }, &.{4});
        try c.close();
        try c.close();
        try saved.close();
        if (i == 19) before = pg.MemoryContextMemAllocated(pg.TopMemoryContext, true);
    }
    const after = pg.MemoryContextMemAllocated(pg.TopMemoryContext, true);
    try std.testing.expect(after <= before + 128 * 1024);
}

pub fn testScrollWritableCteAndForwardReturningKeepTheirTypedResults() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE TEMP TABLE scroll_returning(n integer) ON COMMIT DROP", .{});
    inline for (.{ false, true }) |ordinary| {
        inline for (.{ false, true }) |retained| {
            for (0..3) |operation| {
                _ = try pgzx.spi.exec("TRUNCATE pg_temp.scroll_returning", .{});
                if (operation != 0) _ = try pgzx.spi.exec("INSERT INTO pg_temp.scroll_returning VALUES(42)", .{});
                const statement: [:0]const u8 = switch (operation) {
                    0 => if (ordinary) "INSERT INTO pg_temp.scroll_returning VALUES(42) RETURNING n" else "WITH ins AS (INSERT INTO pg_temp.scroll_returning VALUES(42) RETURNING n) SELECT n FROM ins",
                    1 => if (ordinary) "UPDATE pg_temp.scroll_returning SET n=43 RETURNING n" else "WITH upd AS (UPDATE pg_temp.scroll_returning SET n=43 RETURNING n) SELECT n FROM upd",
                    2 => if (ordinary) "DELETE FROM pg_temp.scroll_returning RETURNING n" else "WITH del AS (DELETE FROM pg_temp.scroll_returning RETURNING n) SELECT n FROM del",
                    else => unreachable,
                };
                var p = if (ordinary) try s.prepare(Empty, statement) else try s.prepareScroll(Empty, statement);
                defer p.close() catch {};
                var kept: if (ordinary) pgzx.spi.SavedPlan(Empty) else pgzx.spi.SavedScrollPlan(Empty) = if (retained) try p.keep() else undefined;
                defer if (retained) kept.close() catch {};
                var c = if (retained) try kept.cursor(s, .{}, .{}) else try p.cursor(.{}, .{});
                defer c.close() catch {};
                const expected: i32 = if (operation == 1) 43 else 42;
                var rows = (if (ordinary) try c.fetch(1) else try c.fetch(.{ .forward = 1 })).typed(i32);
                defer rows.deinit();
                try std.testing.expectEqual(expected, (try rows.next()) orelse return error.MissingScrollRow);
                try std.testing.expect((try rows.next()) == null);
                if (!ordinary) try expectBatch(&c, .{ .relative = 0 }, &.{expected});
                try c.close();
                if (retained) try kept.close();
                try p.close();
                const Receipt = struct { count: i64, n: ?i32 };
                var receipt = try s.queryTyped(Receipt, "SELECT count(*),max(n) FROM pg_temp.scroll_returning", .{});
                defer receipt.deinit();
                try std.testing.expectEqualDeep(Receipt{
                    .count = if (operation == 2) 0 else 1,
                    .n = if (operation == 2) null else expected,
                }, (try receipt.next()) orelse return error.MissingScrollRow);
            }
        }
    }
}

pub fn testScrollZeroColumnSelectRemainsNavigable() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    inline for (.{ false, true }) |retained| {
        var p = try s.prepareScroll(Empty, "SELECT FROM generate_series(1,2)");
        defer p.close() catch {};
        var kept: pgzx.spi.SavedScrollPlan(Empty) = if (retained) try p.keep() else undefined;
        defer if (retained) kept.close() catch {};
        var c = if (retained) try kept.cursor(s, .{}, .{}) else try p.cursor(.{}, .{});
        defer c.close() catch {};
        var rows = try c.fetch(.forward_all);
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expect(rows.next());
        try std.testing.expect(!rows.next());
        try std.testing.expectEqual(2, try c.move(.backward_all));
        try c.close();
        if (retained) try kept.close();
        try p.close();
    }
}

// Only the saved plan crosses SQL calls, never its execution frame or portal.
const Empty = struct {};
var saved_scroll: ?pgzx.spi.SavedScrollPlan(Empty) = null;
var scroll_progress: i32 = 0;
var scroll_cleaned = false;
var transition_result: i32 = 0;

fn scrollMake() !void {
    if (saved_scroll != null) return error.AlreadyPrepared;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(Empty, "SELECT n FROM pg_temp.scroll_source ORDER BY n");
    defer p.close() catch {};
    saved_scroll = try p.keep();
}

fn previousPair(c: *pgzx.spi.ScrollCursor) !i32 {
    try std.testing.expectEqual(1, try c.move(.{ .absolute = -1 }));
    var rows = (try c.fetch(.{ .backward = 2 })).typed(i32);
    defer rows.deinit();
    const first = (try rows.next()) orelse return error.MissingScrollRow;
    const second = (try rows.next()) orelse return error.MissingScrollRow;
    try std.testing.expect((try rows.next()) == null);
    try expectBatch(c, .{ .relative = 0 }, &.{second});
    return first * 10 + second;
}

fn scrollRead() !i32 {
    const owner = if (saved_scroll) |*owner| owner else return error.NoScrollPlan;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var c = try owner.cursor(s, .{}, .{ .read_only = true });
    defer c.close() catch {};
    try expectBatch(&c, .{ .relative = 0 }, &.{});
    const result = try previousPair(&c);
    try c.close();
    try std.testing.expectError(error.SPIClosed, c.fetch(.forward_all));
    try std.testing.expectError(error.SPIClosed, c.move(.backward_all));
    return result;
}

fn scrollClose() !void {
    if (saved_scroll) |*owner| {
        try owner.close();
        try owner.close();
        saved_scroll = null;
    }
}

fn scrollTransition(t: *pgzx.sql.Trigger) !pgzx.sql.TriggerAction {
    transition_result = 0;
    try std.testing.expectEqual(pgzx.sql.Trigger.Event.insert, t.event);
    try std.testing.expectEqual(pgzx.sql.Trigger.Timing.after, t.timing);
    try std.testing.expectEqual(pgzx.sql.Trigger.Level.statement, t.level);
    try std.testing.expectEqualStrings("changed", t.newTableName() orelse return error.MissingTransitionTable);
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    var p = try tables.session.prepareScroll(struct {}, "SELECT n FROM changed ORDER BY n");
    defer p.close() catch {};
    try std.testing.expectError(error.SPITransitionPlan, p.keep());
    const owner = if (saved_scroll) |*owner| owner else return error.NoScrollPlan;
    try std.testing.expectError(error.SPITransitionPlan, owner.cursor(tables.session, .{}, .{}));
    var c = try p.cursor(.{}, .{ .read_only = true });
    defer c.close() catch {};
    transition_result = try previousPair(&c);
    try std.testing.expectEqual(32, transition_result);
    try c.close();
    try p.close();
    return .proceed;
}

fn scrollLock() !void {
    scroll_progress = 0;
    scroll_cleaned = false;
    defer scroll_cleaned = true;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(Empty, "SELECT n FROM pg_temp.scroll_source FOR UPDATE");
    defer p.close() catch {};
    scroll_progress = 1;
    var c = try p.cursor(.{}, .{});
    defer c.close() catch {};
    scroll_progress = 2;
    try c.close();
}

fn scrollWrite(retained: bool, read_only: bool, operation: i32) !void {
    scroll_progress = 0;
    scroll_cleaned = false;
    defer scroll_cleaned = true;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const statement: [:0]const u8 = switch (operation) {
        0 => "INSERT INTO pg_temp.scroll_writes VALUES(42) RETURNING n",
        1 => "UPDATE pg_temp.scroll_writes SET n=43 RETURNING n",
        2 => "DELETE FROM pg_temp.scroll_writes RETURNING n",
        else => return error.InvalidScrollOperation,
    };
    var p = try s.prepareScroll(Empty, statement);
    defer p.close() catch {};
    var kept: ?pgzx.spi.SavedScrollPlan(Empty) = null;
    defer if (kept) |*owner| owner.close() catch {};
    if (retained) kept = try p.keep();
    var before = try s.queryTyped(i64, "SELECT count(*) FROM pg_catalog.pg_cursors", .{});
    const count = (try before.next()) orelse return error.MissingScrollRow;
    before.deinit();
    scroll_progress = 1;
    if (read_only) {
        // Propagate PostgreSQL's native error before the descriptor guard.
        var c = if (retained) try kept.?.cursor(s, .{}, .{ .read_only = true }) else try p.cursor(.{}, .{ .read_only = true });
        defer c.close() catch {};
        return error.ExpectedReadOnlyError;
    }
    for (0..3) |_| {
        if (retained) {
            try std.testing.expectError(error.SPINotCursor, kept.?.cursor(s, .{}, .{}));
        } else {
            try std.testing.expectError(error.SPINotCursor, p.cursor(.{}, .{}));
        }
        // Check before SPI_finish: frame cleanup must not conceal a leaked portal.
        var after = try s.queryTyped(i64, "SELECT count(*) FROM pg_catalog.pg_cursors", .{});
        defer after.deinit();
        try std.testing.expectEqual(count, (try after.next()) orelse return error.MissingScrollRow);
    }
    scroll_progress = 2;
    if (kept) |*owner| try owner.close();
    try p.close();
}

fn scrollFail(moving: bool) !void {
    scroll_progress = 0;
    scroll_cleaned = false;
    defer scroll_cleaned = true;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    // The volatile predicate must run even when MOVE discards the projection.
    var p = try s.prepareScroll(Empty, "SELECT i FROM generate_series(1,4) i WHERE pg_temp.scroll_fault(i)>0");
    defer p.close() catch {};
    var c = try p.cursor(.{}, .{});
    defer c.close() catch {};
    scroll_progress = 1;
    try expectBatch(&c, .{ .forward = 1 }, &.{1});
    scroll_progress = 2;
    try std.testing.expectEqual(1, try c.move(.{ .forward = 1 }));
    scroll_progress = 3;
    if (moving) {
        _ = try c.move(.{ .forward = 1 });
    } else {
        var rows = try c.fetch(.{ .forward = 1 });
        defer rows.deinit();
    }
    scroll_progress = 4;
    try c.close();
    try p.close();
}

fn scrollProgress() i32 {
    return scroll_progress;
}
fn scrollCleaned() bool {
    return scroll_cleaned;
}
fn scrollTransitionResult() i32 {
    return transition_result;
}

comptime {
    pgzx.sql.function("pgzx_scroll_make", scrollMake);
    pgzx.sql.function("pgzx_scroll_read", scrollRead);
    pgzx.sql.function("pgzx_scroll_close", scrollClose);
    pgzx.sql.function("pgzx_scroll_lock", scrollLock);
    pgzx.sql.function("pgzx_scroll_write", scrollWrite);
    pgzx.sql.function("pgzx_scroll_fail", scrollFail);
    pgzx.sql.function("pgzx_scroll_progress", scrollProgress);
    pgzx.sql.function("pgzx_scroll_cleaned", scrollCleaned);
    pgzx.sql.trigger("pgzx_scroll_transition", scrollTransition);
    pgzx.sql.function("pgzx_scroll_transition_result", scrollTransitionResult);
}
