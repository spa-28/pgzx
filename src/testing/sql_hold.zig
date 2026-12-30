const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const Empty = struct {};
const expectError = std.testing.expectError;

pub fn testHoldScrollAcrossFrames() !void {
    const creator = try pgzx.spi.connect();
    var c = blk: {
        defer pgzx.spi.finish();
        break :blk try creator.openHoldScroll(struct { n: i32 }, "SELECT i FROM generate_series(1,$1) i ORDER BY i", .{ .n = 4 });
    };
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    defer c.close(s) catch {};
    try std.testing.expectEqual(1, try c.move(s, .{ .absolute = 3 }));
    var rows = (try c.fetch(s, .{ .backward = 1 })).typed(i32);
    defer rows.deinit();
    try std.testing.expectEqual(2, (try rows.next()) orelse return error.MissingRow);
    try expectError(error.SPIWrongSession, c.move(creator, .forward_all));
    try expectError(error.SPIInvalidCount, c.move(s, .{ .relative = std.math.minInt(i64) }));
    try expectError(error.SPIInvalidCount, c.fetch(s, .{ .backward = std.math.maxInt(u64) }));
    try std.testing.expectEqual(2, try c.move(s, .forward_all));
    var alias = c;
    try c.close(s);
    try c.close(s);
    try expectError(error.SPIClosed, alias.move(s, .backward_all));
    try alias.close(s);
}

pub fn testHoldBoundNullAndIndependentBatches() !void {
    var c = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        break :blk try s.openHold(struct { ?[]const u8, []const u8 }, "VALUES ($1), ($2 || ';') /* ; */;", .{ null, "bound" });
    };
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    defer c.close(s) catch {};
    var scratch = try pgzx.mem.createTempAllocSet("hold caller", .{ .parent = s.work });
    defer scratch.deinit();
    for ([_]i64{ -1, 0, std.math.maxInt(c_long) }) |count| try expectError(error.SPIInvalidCount, c.fetch(s, count));
    var first = (try c.fetch(s, 1)).typed(?[]const u8);
    defer first.deinit();
    var second = (try c.fetch(s, 2)).typed(?[]const u8);
    defer second.deinit();
    var eof = (try c.fetch(s, 1)).typed(?[]const u8);
    defer eof.deinit();
    try c.close(s);
    try std.testing.expectEqual(scratch.context(), pg.CurrentMemoryContext);
    try std.testing.expect((try eof.next()) == null);
    try std.testing.expectEqualStrings("bound;", (try second.next()).?.?);
    try std.testing.expect((try first.next()).? == null);
    try std.testing.expect((try first.next()) == null);
}

pub fn testHoldBorrowedRowAndDestinationCopy() !void {
    var c = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        break :blk try s.openHold(Empty, "SELECT 'held'::text", .{});
    };
    var destination = try pgzx.mem.createTempAllocSet("hold destination", .{ .parent = pg.CurrentMemoryContext });
    defer destination.deinit();
    const copy = blk: {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        defer c.close(s) catch {};
        var rows = try c.fetch(s, 1);
        defer rows.deinit();
        try std.testing.expect(rows.next());
        const borrowed = try rows.getBorrowed([]const u8, 1);
        const owned = try rows.get([]const u8, 1);
        try std.testing.expect(borrowed.ptr != owned.ptr);
        try std.testing.expectEqual(destination.context(), pg.GetMemoryChunkContext(@constCast(owned.ptr)));
        try c.close(s);
        try std.testing.expectEqualStrings("held", borrowed);
        try std.testing.expect(!rows.next());
        break :blk owned;
    };
    try std.testing.expectEqualStrings("held", copy);
}

pub fn testHoldSingleDeclarationAndWrongFrame() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try expectError(error.InvalidSqlText, s.openHold(Empty, "SELECT 1\x00; SELECT 2", .{}));
    try expectError(error.SPINotCursor, s.openHoldScroll(Empty, "SELECT 1; CREATE TEMP TABLE held_tail(n int)", .{}));
    var safe = try s.queryTyped(bool, "SELECT to_regclass('pg_temp.held_tail') IS NULL", .{});
    defer safe.deinit();
    try std.testing.expect((try safe.next()).?);
    var c = try s.openHold(Empty, "SELECT 42", .{});
    defer c.close(s) catch {};
    {
        const nested = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        try expectError(error.SPIWrongSession, s.openHold(Empty, "SELECT 1", .{}));
        try expectError(error.SPIWrongSession, c.fetch(s, 1));
        try expectError(error.SPIWrongSession, c.close(s));
        var rows = (try c.fetch(nested, 1)).typed(i32);
        defer rows.deinit();
        try std.testing.expectEqual(42, (try rows.next()).?);
    }
    try c.close(s);
}

fn syntaxError(native: ?[:0]const u8) ![*c]pg.ErrorData {
    const parent = pg.CurrentMemoryContext;
    const owner = pg.CurrentResourceOwner;
    try pgzx.err.wrap(pg.BeginInternalSubTransaction, .{null});
    defer {
        _ = pg.MemoryContextSwitchTo(parent);
        pg.RollbackAndReleaseCurrentSubTransaction();
        pg.CurrentResourceOwner = owner;
    }
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const stack = pg.error_context_stack;
    if (native) |sql|
        try expectError(error.PGErrorStack, pgzx.spi.exec(sql, .{}))
    else
        try expectError(error.PGErrorStack, s.openHold(Empty, "SELECT (", .{}));
    _ = pg.MemoryContextSwitchTo(parent);
    const report = pg.CopyErrorData();
    pg.FlushErrorState();
    try std.testing.expect(pg.error_context_stack == stack);
    return report;
}

pub fn testHoldSyntaxErrorMatchesNativeDeclaration() !void {
    const held = try syntaxError(null);
    defer pg.FreeErrorData(held);
    try std.testing.expect(held.*.internalquery != null);
    const sql = std.mem.span(held.*.internalquery);
    try std.testing.expect(std.mem.startsWith(u8, sql, "DECLARE "));
    try std.testing.expect(std.mem.endsWith(u8, sql, " NO SCROLL CURSOR WITH HOLD FOR SELECT ("));
    const native = try syntaxError(sql);
    defer pg.FreeErrorData(native);
    try std.testing.expectEqual(pg.ERRCODE_SYNTAX_ERROR, held.*.sqlerrcode);
    try std.testing.expectEqual(native.*.cursorpos, held.*.cursorpos);
    try std.testing.expectEqual(native.*.internalpos, held.*.internalpos);
    try std.testing.expectEqualStrings(std.mem.span(native.*.internalquery), sql);
}

// SQL CLOSE calls ExecutorFinish before removing the still-READY portal.
const Closing = struct {
    var previous: pg.ExecutorFinish_hook_type = null;
    var cursor: pgzx.spi.HoldScrollCursor = undefined;
    var result: anyerror!void = error.FinishNotCalled;

    fn finish(desc: [*c]pg.QueryDesc) callconv(.c) void {
        pg.ExecutorFinish_hook = previous;
        result = reenter();
        if (previous) |hook| hook(desc) else pg.standard_ExecutorFinish(desc);
    }

    fn fail(_: [*c]pg.QueryDesc) callconv(.c) void {
        pg.ExecutorFinish_hook = previous;
        pgzx.elog.ereport(@src(), .Error, .{ pgzx.elog.errcode(pg.ERRCODE_RAISE_EXCEPTION), pgzx.elog.errmsg("held executor finish failed", .{}) });
    }

    fn reenter() !void {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        // Probe with an invalid count first. Even without the guard, this
        // cannot reach native navigation on the half-dropped portal.
        try expectError(error.SPIPlanBusy, cursor.move(s, .{ .forward = std.math.maxInt(u64) }));
        try expectError(error.SPIPlanBusy, cursor.fetch(s, .{ .forward = 1 }));
        try expectError(error.SPIPlanBusy, cursor.move(s, .forward_all));
        try expectError(error.SPIPlanBusy, cursor.close(s));
    }
};

pub fn testHoldRejectsReentryDuringSqlClose() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    Closing.cursor = try s.openHoldScroll(Empty, "SELECT 50506::integer", .{});
    defer Closing.cursor.close(s) catch {};
    var names = try s.queryTyped([]const u8, "SELECT quote_ident(name) FROM pg_cursors WHERE statement LIKE 'DECLARE % FOR SELECT 50506::integer'", .{});
    defer names.deinit();
    const close = try std.fmt.allocPrintSentinel(pgzx.mem.PGCurrentContextAllocator, "CLOSE {s}", .{(try names.next()).?}, 0);
    Closing.result = error.FinishNotCalled;
    Closing.previous = pg.ExecutorFinish_hook;
    pg.ExecutorFinish_hook = Closing.finish;
    defer pg.ExecutorFinish_hook = Closing.previous;
    _ = try pgzx.spi.exec(close, .{});
    try Closing.result;
    try expectError(error.SPIClosed, Closing.cursor.fetch(s, .forward_all));
}

pub fn testHoldExternalCloseAndReplacement() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var c = try s.openHoldScroll(Empty, "SELECT 50504::integer", .{});
    defer c.close(s) catch {};
    var alias = c;
    _ = try pgzx.spi.exec(
        \\DO $$ DECLARE x text; BEGIN
        \\  SELECT name INTO STRICT x FROM pg_cursors WHERE is_holdable AND is_scrollable AND statement LIKE 'DECLARE % FOR SELECT 50504::integer';
        \\  EXECUTE format('CLOSE %I', x);
        \\  EXECUTE format('DECLARE %I SCROLL CURSOR WITH HOLD FOR SELECT 50505::integer', x);
        \\END $$;
    , .{});
    try expectError(error.SPIClosed, c.fetch(s, .forward_all));
    try expectError(error.SPIClosed, alias.move(s, .backward_all));
    try c.close(s);
    try alias.close(s);
    _ = try pgzx.spi.exec(
        \\DO $$ DECLARE x text; n integer; BEGIN
        \\  SELECT name INTO STRICT x FROM pg_cursors WHERE statement LIKE 'DECLARE % FOR SELECT 50505::integer';
        \\  EXECUTE format('FETCH NEXT FROM %I', x) INTO STRICT n;
        \\  IF n IS DISTINCT FROM 50505 THEN RAISE EXCEPTION 'wrong replacement row'; END IF;
        \\  EXECUTE format('CLOSE %I', x);
        \\END $$;
    , .{});
}

fn transition(t: *pgzx.sql.Trigger) !pgzx.sql.TriggerAction {
    const outer = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var c = try outer.openHoldScroll(Empty, "SELECT 1", .{});
    defer c.close(outer) catch {};
    const s = (try t.connectTransitions()).session;
    defer pgzx.spi.finish();
    try expectError(error.SPITransitionPlan, s.openHold(Empty, "SELECT * FROM changed", .{}));
    try expectError(error.SPITransitionPlan, s.openHoldScroll(Empty, "SELECT 1", .{}));
    try expectError(error.SPITransitionPlan, c.fetch(s, .forward_all));
    try expectError(error.SPITransitionPlan, c.move(s, .backward_all));
    try expectError(error.SPITransitionPlan, c.close(s));
    return .proceed;
}

comptime {
    pgzx.sql.trigger("pgzx_hold_transition", transition);
}

pub fn testHoldRejectsTransitionFrames() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.hold_transition() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_hold_transition' LANGUAGE C;
        \\CREATE TEMP TABLE hold_transition(n integer) ON COMMIT DROP;
        \\CREATE TRIGGER held AFTER INSERT ON hold_transition REFERENCING NEW TABLE AS changed FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.hold_transition();
        \\INSERT INTO hold_transition VALUES(42);
    , .{});
}

// Measure live top-level allocations, not just block growth: an existing
// block may have room for hundreds of leaked owner records.
fn topUsed() usize {
    var counters = std.mem.zeroes(pg.MemoryContextCounters);
    pg.TopMemoryContext.*.methods.*.stats.?(pg.TopMemoryContext, null, null, &counters, false);
    return counters.totalspace - counters.freespace;
}

pub fn testHoldRepeatedCleanupHasBoundedMemory() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var before: usize = 0;
    var used: usize = 0;
    for (0..220) |i| {
        var c = try s.openHold(Empty, "SELECT 1", .{});
        try c.close(s);
        if (i == 19) {
            before = pg.MemoryContextMemAllocated(pg.TopMemoryContext, true);
            used = topUsed();
        }
    }
    try std.testing.expect(topUsed() <= used + 8 * 1024);
    try std.testing.expect(pg.MemoryContextMemAllocated(pg.TopMemoryContext, true) <= before + 128 * 1024);
}

// Only the handles survive SQL calls. Keep stale ones until SQL tests close them.
var forward: ?pgzx.spi.HoldCursor = null;
var scroll: ?pgzx.spi.HoldScrollCursor = null;

fn holdOpen(scrolling: bool) !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const query = "SELECT n FROM pg_temp.hold_source";
    if (scrolling) {
        if (scroll != null) return error.HoldAlreadyOpen;
        scroll = try s.openHoldScroll(Empty, query, .{});
    } else {
        if (forward != null) return error.HoldAlreadyOpen;
        forward = try s.openHold(Empty, query, .{});
    }
}

fn holdNext(scrolling: bool) !?i32 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const batch = if (scrolling) blk: {
        if (scroll == null) return error.NoHoldCursor;
        break :blk try scroll.?.fetch(s, .{ .forward = 1 });
    } else blk: {
        if (forward == null) return error.NoHoldCursor;
        break :blk try forward.?.fetch(s, 1);
    };
    var rows = batch.typed(i32);
    defer rows.deinit();
    return try rows.next();
}

fn holdMove(position: i32) !i64 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (scroll == null) return error.NoHoldCursor;
    return @intCast(try scroll.?.move(s, .{ .absolute = position }));
}

fn holdClose(scrolling: bool) !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (scrolling) {
        if (scroll) |*c| try c.close(s);
        scroll = null;
    } else {
        if (forward) |*c| try c.close(s);
        forward = null;
    }
}

fn holdCloseProbe(recovered: bool) !void {
    try disposable();
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const c = if (scroll) |*cursor| cursor else return error.NoHoldCursor;
    if (!recovered) {
        Closing.previous = pg.ExecutorFinish_hook;
        pg.ExecutorFinish_hook = Closing.fail;
        defer pg.ExecutorFinish_hook = Closing.previous;
        return c.close(s);
    }
    defer scroll = null;
    // Never enter the executor on a damaged portal, even if the guard regresses.
    const blocked = expectError(error.SPIClosed, c.move(s, .{ .forward = std.math.maxInt(u64) }));
    if (blocked) |_| try expectError(error.SPIClosed, c.fetch(s, .forward_all)) else |_| {}
    try c.close(s);
    try blocked;
}

fn holdExternalClose() !void {
    try disposable();
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const c = if (scroll) |*cursor| cursor else return error.NoHoldCursor;
    var names = try s.queryTyped([]const u8, "SELECT name FROM pg_cursors WHERE is_holdable AND is_scrollable AND name ~ '^pgzx_hold_[0-9]+$'", .{});
    defer names.deinit();
    const name = try pgzx.mem.PGCurrentContextAllocator.dupeSentinel(u8, (try names.next()) orelse return error.NoHoldCursor, 0);
    const sql = try std.fmt.allocPrintSentinel(pgzx.mem.PGCurrentContextAllocator,
        \\DO $$ BEGIN EXECUTE 'CLOSE {s}'; RAISE EXCEPTION 'expected CLOSE failure';
        \\EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'held executor finish failed' THEN RAISE; END IF; END $$
    , .{name}, 0);
    Closing.previous = pg.ExecutorFinish_hook;
    pg.ExecutorFinish_hook = Closing.fail;
    defer pg.ExecutorFinish_hook = Closing.previous;
    _ = try pgzx.spi.exec(sql, .{});
    // Fail the transaction before COMMIT if native persistence would be unsafe.
    const portal = try pgzx.err.wrap(pg.SPI_cursor_find, .{name.ptr});
    if (portal == null or portal.*.status != pg.PORTAL_FAILED) return error.HoldCloseNotFailed;
    try expectError(error.SPIClosed, c.move(s, .{ .forward = std.math.maxInt(u64) }));
}

const ReplaceDeclaration = struct {
    var previous: pg.ProcessUtility_hook_type = null;
    var scrolling: bool = false;

    fn utility(stmt: [*c]pg.PlannedStmt, sql: [*c]const u8, read_only: bool, context: pg.ProcessUtilityContext, params: pg.ParamListInfo, env: ?*pg.QueryEnvironment, dest: [*c]pg.DestReceiver, qc: [*c]pg.QueryCompletion) callconv(.c) void {
        pg.ProcessUtility_hook = previous;
        const next = previous orelse &pg.standard_ProcessUtility;
        next(stmt, sql, read_only, context, params, env, dest, qc);
        if (stmt.*.utilityStmt.*.type != pg.T_DeclareCursorStmt) return;
        const decl: *pg.DeclareCursorStmt = @ptrCast(@alignCast(stmt.*.utilityStmt));
        const name = std.mem.span(decl.portalname);
        var buffer: [256]u8 = undefined;
        const replacement = std.fmt.bufPrintSentinel(&buffer, "CLOSE {s}; DECLARE {s} {s}SCROLL CURSOR WITH HOLD FOR SELECT 99", .{ name, name, if (scrolling) "" else "NO " }, 0) catch unreachable;
        if (pg.SPI_connect() != pg.SPI_OK_CONNECT or pg.SPI_execute(replacement.ptr, false, 0) != pg.SPI_OK_UTILITY or pg.SPI_finish() != pg.SPI_OK_FINISH)
            pgzx.elog.ErrorThrow(@src(), "could not replace declaration", .{});
    }
};

fn holdReplace(scrolling: bool) !void {
    try disposable();
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    ReplaceDeclaration.scrolling = scrolling;
    ReplaceDeclaration.previous = pg.ProcessUtility_hook;
    pg.ProcessUtility_hook = ReplaceDeclaration.utility;
    defer pg.ProcessUtility_hook = ReplaceDeclaration.previous;
    try expectError(error.SPINotCursor, s.openHold(Empty, "SELECT 1", .{}));
}

fn holdProbe(query: []const u8) !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const statement = try pgzx.mem.PGCurrentContextAllocator.dupeSentinel(u8, query, 0);
    var c = try s.openHold(Empty, statement, .{});
    try c.close(s);
}

// Called by the held query itself while COMMIT is materializing it.
fn holdActive(n: i32) !i32 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (scroll == null) return error.NoHoldCursor;
    try expectError(error.SPIPlanBusy, scroll.?.move(s, .{ .absolute = 0 }));
    try expectError(error.SPIPlanBusy, scroll.?.fetch(s, .{ .forward = 1 }));
    try expectError(error.SPIPlanBusy, scroll.?.close(s));
    return n;
}

const Bound = struct { text: []const u8, missing: ?[]const u8 };

fn holdBind(text: []const u8) !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (forward != null) return error.HoldAlreadyOpen;
    forward = try s.openHold(Bound, "SELECT $1, $2", .{ .text = text, .missing = null });
}

fn holdReadBound() ![]const u8 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (forward == null) return error.NoHoldCursor;
    var rows = (try forward.?.fetch(s, 1)).typed(Bound);
    defer rows.deinit();
    const row = (try rows.next()) orelse return error.MissingRow;
    if (row.missing != null) return error.ExpectedNull;
    return row.text;
}

const disposable = @import("fmgr.zig").requireDisposable;
const Mood = pgzx.sql.Enum(.{ .schema = "pgzx_hold_test", .name = "mood" }, enum { ok, sad });
const Box = pgzx.sql.Composite(.{ .schema = "pgzx_hold_test", .name = "box" }, struct { m: Mood, items: pgzx.sql.Array(i32) });

fn holdNamedOpen(box: Box) !void {
    try disposable();
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (scroll != null) return error.HoldAlreadyOpen;
    scroll = try s.openHoldScroll(struct { Box }, "SELECT $1", .{box});
}

const ReplaceMood = pgzx.sql.Custom(.{ .schema = "pg_catalog", .name = "bytea" }, struct {
    pub const Value = void;
    pub const storage: pgzx.sql.StorageLayout = .{ .length = null, .alignment = .int };

    pub fn encode(_: void) ![]const u8 {
        _ = try pgzx.spi.exec(
            \\ALTER TYPE pgzx_hold_test.mood RENAME TO prior;
            \\CREATE TYPE pgzx_hold_test.mood AS ENUM ('ok','sad');
            \\ALTER TYPE pgzx_hold_test.box ALTER ATTRIBUTE m TYPE pgzx_hold_test.mood;
        , .{});
        return "";
    }
});

fn holdNamedCheck() !void {
    try disposable();
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (scroll == null) return error.NoHoldCursor;
    {
        var rows = (try scroll.?.fetch(s, .{ .forward = 1 })).typed(Box);
        defer rows.deinit();
        const box = (try rows.next()) orelse return error.MissingRow;
        try std.testing.expect(box.value.m.value == .sad);
        try std.testing.expectEqualSlices(i32, &.{-1}, box.value.items.lower_bounds);
        try std.testing.expectEqualSlices(?i32, &.{ 4, null, 6 }, box.value.items.elements);
    }
    try scroll.?.close(s);
    scroll = null;
    // Even NULL captures nested identities before the later encoder runs.
    const Params = struct { ?Box, ReplaceMood };
    try expectError(error.SqlTypeMismatch, s.openHold(Params, "SELECT $1, $2", .{ null, .{ .value = {} } }));
}

comptime {
    pgzx.sql.function("pgzx_hold_named_open", holdNamedOpen);
    pgzx.sql.function("pgzx_hold_named_check", holdNamedCheck);
    pgzx.sql.function("pgzx_hold_active", holdActive);
    pgzx.sql.function("pgzx_hold_bind", holdBind);
    pgzx.sql.function("pgzx_hold_read_bound", holdReadBound);
    pgzx.sql.function("pgzx_hold_open", holdOpen);
    pgzx.sql.function("pgzx_hold_next", holdNext);
    pgzx.sql.function("pgzx_hold_move", holdMove);
    pgzx.sql.function("pgzx_hold_close", holdClose);
    pgzx.sql.function("pgzx_hold_probe", holdProbe);
    pgzx.sql.function("pgzx_hold_close_probe", holdCloseProbe);
    pgzx.sql.function("pgzx_hold_external_close", holdExternalClose);
    pgzx.sql.function("pgzx_hold_replace", holdReplace);
}
