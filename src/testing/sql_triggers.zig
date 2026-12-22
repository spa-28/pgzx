const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const pg = pgzx.pg;

fn change(t: *sql.Trigger) !sql.TriggerAction {
    const v = try t.new(i32, 1);
    if (v < 0) return .skip;
    try t.setNew(1, v + 1);
    return .proceed;
}

pub fn testTriggerBeforeInsert() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_change() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_change' LANGUAGE C;
        \\CREATE TEMP TABLE pgzx_trigger_insert(v integer);
        \\CREATE TRIGGER change BEFORE INSERT ON pgzx_trigger_insert FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_change();
        \\INSERT INTO pgzx_trigger_insert VALUES (4),(-1);
    , .{});
    var rows = try s.query("SELECT v FROM pgzx_trigger_insert", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(5, try rows.get(i32, 1));
    try std.testing.expect(!rows.next());
}

fn edit(t: *sql.Trigger) !sql.TriggerAction {
    try std.testing.expectEqual(sql.Trigger.Level.row, t.level);
    try std.testing.expectEqual(sql.Trigger.Timing.before, t.timing);
    const n = try t.new(i32, 1);
    const old_n = if (t.event == .update) try t.old(i32, 1) else null;
    const old_text = if (t.event == .update) try t.old(?[]const u8, 2) else null;
    // Edits/reads must target the trigger call context, not this SPI frame;
    // its memory is destroyed before the replacement tuple reaches PostgreSQL.
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try t.setNew(1, n + 10);
    // These copies outlive the intermediate tuple freed by the next edit.
    const text = try t.new(?[]const u8, 2);
    const bytes = try t.new(sql.Bytea, 3);
    try t.setNew(2, @as(?[]const u8, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try t.new(?[]const u8, 2));
    try t.setNew(1, try t.new(i32, 1) + 1);
    if (n != 0) try t.setNew(2, @as(?[]const u8, text orelse "filled"));
    try t.setNew(3, bytes);
    if (old_n) |v| {
        try std.testing.expectEqual(v, try t.old(i32, 1));
        if (old_text) |s| {
            try std.testing.expectEqualStrings(s, (try t.old(?[]const u8, 2)).?);
        } else try std.testing.expectEqual(@as(?[]const u8, null), try t.old(?[]const u8, 2));
    }
    return .proceed;
}

pub fn testTriggerSequentialEditsAndTupleLifetime() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_edit() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_edit' LANGUAGE C;
        \\CREATE TEMP TABLE pgzx_trigger_edit(v integer,t text,b bytea);
        \\ALTER TABLE pgzx_trigger_edit ALTER COLUMN t SET STORAGE EXTERNAL;
        \\ALTER TABLE pgzx_trigger_edit ALTER COLUMN b SET STORAGE EXTERNAL;
        \\INSERT INTO pgzx_trigger_edit VALUES(5,repeat('old',20000),decode(repeat('00ff',15000),'hex'));
        \\CREATE TRIGGER edit BEFORE INSERT OR UPDATE ON pgzx_trigger_edit FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_edit();
        \\UPDATE pgzx_trigger_edit SET v=105,t=repeat('new',20000);
        \\INSERT INTO pgzx_trigger_edit VALUES(0,'null me',decode('00ff','hex')),(1,NULL,decode('ff00','hex'));
    , .{});
    var rows = try s.query("SELECT v,t IS NULL,t='filled',t=repeat('new',20000),octet_length(b),encode(substr(b,1,2),'hex') FROM pgzx_trigger_edit ORDER BY v", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(11, try rows.get(i32, 1));
    try std.testing.expect(try rows.get(bool, 2));
    try std.testing.expectEqualStrings("00ff", try rows.get([]const u8, 6));
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(12, try rows.get(i32, 1));
    try std.testing.expect(try rows.get(bool, 3));
    try std.testing.expectEqualStrings("ff00", try rows.get([]const u8, 6));
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(116, try rows.get(i32, 1));
    try std.testing.expect(try rows.get(bool, 4));
    try std.testing.expectEqual(30000, try rows.get(i32, 5));
    try std.testing.expectEqualStrings("00ff", try rows.get([]const u8, 6));
    try std.testing.expect(!rows.next());
}

fn delete(t: *sql.Trigger) !sql.TriggerAction {
    try std.testing.expectEqual(sql.Trigger.Event.delete, t.event);
    return if (try t.old(i32, 1) < 0) .skip else .proceed;
}

fn log(t: *sql.Trigger) !sql.TriggerAction {
    const old_n = if (t.level == .row and t.event != .insert) try t.old(i32, 1) else 0;
    const new_n = if (t.level == .row and t.event != .delete) try t.new(i32, 1) else 0;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = s;
    const query = try std.fmt.allocPrintSentinel(pgzx.mem.PGCurrentContextAllocator, "INSERT INTO pgzx_trigger_log VALUES ('{s}','{s}','{s}',{d},{d})", .{ @tagName(t.event), @tagName(t.timing), @tagName(t.level), old_n, new_n }, 0);
    _ = try pgzx.spi.exec(query, .{});
    // Row reads also work while SPI has changed CurrentMemoryContext.
    if (t.level == .row and t.event != .delete) try std.testing.expectEqual(new_n, try t.new(i32, 1));
    if (t.level == .statement) {
        try std.testing.expectError(error.SqlTriggerOperation, t.old(?i32, 1));
        try std.testing.expectError(error.SqlTriggerOperation, t.new(?i32, 1));
        try std.testing.expectError(error.SqlTriggerOperation, t.setNew(1, @as(i32, 1)));
    }
    return .skip; // Ignored for AFTER and statement triggers.
}

pub fn testTriggerAfterDeleteAndZeroRowStatement() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_log() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_log' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_delete() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_delete' LANGUAGE C;
        \\CREATE TEMP TABLE pgzx_trigger_log(event text,timing text,level text,old_n integer,new_n integer);
        \\CREATE TEMP TABLE pgzx_trigger_logged(v integer);
        \\CREATE TRIGGER log AFTER INSERT OR UPDATE OR DELETE ON pgzx_trigger_logged FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_log();
        \\CREATE TRIGGER del BEFORE DELETE ON pgzx_trigger_logged FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_delete();
        \\CREATE TRIGGER stmt_before BEFORE UPDATE OR TRUNCATE ON pgzx_trigger_logged FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.pgzx_log();
        \\CREATE TRIGGER stmt_after AFTER UPDATE OR TRUNCATE ON pgzx_trigger_logged FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.pgzx_log();
        \\INSERT INTO pgzx_trigger_logged VALUES(1),(-1);
        \\UPDATE pgzx_trigger_logged SET v=2 WHERE v=1;
        \\UPDATE pgzx_trigger_logged SET v=99 WHERE false;
        \\DELETE FROM pgzx_trigger_logged;
    , .{});
    var rows = try s.query("SELECT (SELECT array_agg(v) FROM pgzx_trigger_logged),count(*)," ++
        "count(*) FILTER(WHERE event='insert' AND level='row')," ++
        "count(*) FILTER(WHERE event='update' AND old_n=1 AND new_n=2)," ++
        "count(*) FILTER(WHERE event='delete' AND old_n=2)," ++
        "count(*) FILTER(WHERE level='statement') FROM pgzx_trigger_log", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const remaining = try rows.get(sql.Array(i32), 1);
    try std.testing.expectEqual(@as(usize, 1), remaining.elements.len);
    try std.testing.expectEqual(@as(?i32, -1), remaining.elements[0]);
    inline for (.{ 8, 2, 1, 1, 4 }, 2..) |expected, column|
        try std.testing.expectEqual(expected, try rows.get(i64, column));
    _ = try pgzx.spi.exec("TRUNCATE pgzx_trigger_logged", .{});
    var truncate = try s.query("SELECT count(*) FROM pgzx_trigger_log WHERE event='truncate' AND level='statement'", .{});
    defer truncate.deinit();
    try std.testing.expect(truncate.next());
    try std.testing.expectEqual(2, try truncate.get(i64, 1));
}

fn generatedReads(t: *sql.Trigger) !sql.TriggerAction {
    if (t.event != .insert) {
        const x = try t.old(i32, 1);
        try std.testing.expectEqual(x * 2, try t.old(i32, 2));
        if (comptime pg.PG_VERSION_NUM >= 180000)
            try std.testing.expectError(error.SqlTriggerOperation, t.old(?i32, 4));
    }
    if (t.event != .delete) {
        const x = try t.new(i32, 1);
        // A genuine NULL is still readable. An unavailable value is not NULL.
        try std.testing.expect((try t.new(?i32, 3)) == null);
        if (t.timing == .before) {
            try std.testing.expectError(error.SqlTriggerOperation, t.new(?i32, 2));
            try std.testing.expectError(error.SqlTriggerOperation, t.new(i32, 2));
        } else {
            try std.testing.expectEqual(x * 2, try t.new(i32, 2));
        }
        if (comptime pg.PG_VERSION_NUM >= 180000)
            try std.testing.expectError(error.SqlTriggerOperation, t.new(?i32, 4));
    }
    return .proceed;
}

pub fn testTriggerGeneratedColumnReadAvailability() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const virtual = if (pg.PG_VERSION_NUM >= 180000) ", v integer GENERATED ALWAYS AS (x * 3) VIRTUAL" else "";
    _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_generated(x integer, g integer GENERATED ALWAYS AS (x * 2) STORED, nullable integer" ++ virtual ++ ")", .{});
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_generated_reads() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_generated_reads' LANGUAGE C;
        \\CREATE TRIGGER b BEFORE INSERT OR UPDATE OR DELETE ON pgzx_generated FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_generated_reads();
        \\CREATE TRIGGER a AFTER INSERT OR UPDATE OR DELETE ON pgzx_generated FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_generated_reads();
        \\INSERT INTO pgzx_generated(x) VALUES(2);
        \\UPDATE pgzx_generated SET x=7;
    , .{});
    var rows = try s.queryTyped(i32, "DELETE FROM pgzx_generated RETURNING g", .{});
    defer rows.deinit();
    try std.testing.expectEqual(14, (try rows.next()).?);
}

fn readOld(t: *sql.Trigger) !sql.TriggerAction {
    _ = try t.old(?i32, 1);
    return .proceed;
}
fn readNew(t: *sql.Trigger) !sql.TriggerAction {
    _ = try t.new(?i32, 1);
    return .proceed;
}
fn writeNew(t: *sql.Trigger) !sql.TriggerAction {
    try t.setNew(1, @as(i32, 99));
    return .proceed;
}
fn proceed(_: *sql.Trigger) sql.TriggerAction {
    return .proceed;
}

// Observation flags only; no executor/tuple data is retained between calls.
var cleaned = false;
var continued = false;
fn wasCleaned() bool {
    return cleaned;
}
fn didContinue() bool {
    return continued;
}
fn invalid(t: *sql.Trigger) !sql.TriggerAction {
    cleaned = false;
    continued = false;
    defer cleaned = true;
    switch (try t.new(i32, 1)) {
        0 => _ = try t.new(?i64, 2),
        1 => _ = try t.new(i32, 2),
        2 => _ = try t.new(i32, 0),
        3 => _ = try t.new(i32, 99),
        4 => _ = try t.new(?i32, 3),
        5 => try t.setNew(3, @as(?i32, null)),
        6 => try t.setNew(2, @as(?i32, null)),
        7 => try t.setNew(4, try sql.Numeric.parse("1000")),
        8 => try t.setNew(4, @as(?sql.Numeric, null)),
        9 => try t.setNew(5, @as(i32, 99)),
        10 => try t.setNew(5, @as(?i32, null)),
        11 => try t.setNew(6, @as(i32, -1)),
        12 => try t.setNew(6, @as(?i32, null)),
        13 => _ = try t.new([]const u8, 2),
        14 => try t.setNew(7, @as(?i32, null)),
        15 => try t.setNew(7, @as(i32, -1)),
        16 => try t.setNew(2, @as([]const u8, "bad\x00text")),
        17 => _ = try sql.Numeric.parse("invalid trigger numeric"),
        18 => {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
        },
        19 => return error.TriggerCallbackFailed,
        20 => {
            _ = sql.Numeric.parse("invalid trigger numeric") catch null;
            try t.setNew(1, @as(i32, 99));
            continued = true;
        },
        21 => {
            _ = sql.Numeric.parse("invalid trigger numeric") catch null;
            return .proceed; // invoke must not return success with a pending error.
        },
        22 => {
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var rows = try s.query("SELECT decode('00ff','hex')", .{});
            defer rows.deinit();
            if (!rows.next()) return error.MissingRow;
            const bytes = try rows.getBorrowed(sql.Bytea, 1);
            rows.deinit();
            try t.setNew(8, bytes);
        },
        23 => {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = sql.Numeric.parse("invalid trigger numeric") catch null;
            // Legacy exec must refuse a command with an already pending error,
            // not re-checkpoint the frame or issue this INSERT.
            _ = try pgzx.spi.exec("INSERT INTO pgzx_trigger_recovery_probe VALUES(1)", .{});
            continued = true;
        },
        else => return .proceed,
    }
    return .proceed;
}

pub fn testTriggerMetadataGuards() !void {
    const boundary = @import("../pgzx/sql/trigger.zig");
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(proceed, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(proceed, &call));
    var info: pg.FmgrInfo = std.mem.zeroes(pg.FmgrInfo);
    call.flinfo = &info;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(proceed, &call));
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.pgzx_context() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_proceed' LANGUAGE C", .{});
    var rows = try s.query("SELECT 'pg_temp.pgzx_context()'::regprocedure::oid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    info.fn_oid = (try rows.get(sql.Oid, 1)).value;
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    var node = pg.Node{ .type = pg.T_EventTriggerData };
    call.context = &node;
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    info.fn_retset = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(proceed, &call));
    info.fn_retset = false;
    call.nargs = 1;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(proceed, &call));
    call.nargs = 0;
    var data: pg.TriggerData = std.mem.zeroes(pg.TriggerData);
    data.type = pg.T_TriggerData;
    call.context = @ptrCast(&data);
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    var relation: pg.RelationData = std.mem.zeroes(pg.RelationData);
    data.tg_relation = &relation;
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    relation.rd_att = try pgzx.err.wrap(pg.CreateTemplateTupleDesc, .{@as(c_int, 1)});
    defer pg.FreeTupleDesc(relation.rd_att);
    data.tg_event = pg.TRIGGER_EVENT_ROW | pg.TRIGGER_EVENT_BEFORE | pg.TRIGGER_EVENT_INSTEAD;
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    data.tg_event = pg.TRIGGER_EVENT_ROW | pg.TRIGGER_EVENT_TRUNCATE;
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    data.tg_event = pg.TRIGGER_EVENT_INSTEAD;
    try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    inline for (.{ pg.TRIGGER_EVENT_INSERT, pg.TRIGGER_EVENT_UPDATE, pg.TRIGGER_EVENT_DELETE }) |event| {
        data.tg_event = pg.TRIGGER_EVENT_ROW | pg.TRIGGER_EVENT_BEFORE | event;
        try std.testing.expectError(error.SqlTriggerContext, boundary.invoke(proceed, &call));
    }
}

fn recoveredParent() !i32 {
    const parent = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var plan = try parent.prepare(struct {}, "SELECT 42::int4");
    defer plan.close() catch {};
    var cursor = try plan.cursor(.{}, .{});
    defer cursor.close() catch {};
    {
        const child = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("SELECT pg_temp.pgzx_trigger_recover()", .{});
        const args = pgzx.spi.Args{ .types = &.{pg.INT4OID}, .values = &.{.{ .value = 1, .isnull = false }} };
        _ = try pgzx.spi.exec("SELECT pg_temp.pgzx_trigger_recover() + $1", .{ .args = args });
        var nested = try child.prepare(struct {}, "SELECT pg_temp.pgzx_trigger_recover()");
        defer nested.close() catch {};
        var rows = try nested.query(.{}, .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqual(9, try rows.get(i32, 1));
        var nested_cursor = try nested.cursor(.{}, .{});
        defer nested_cursor.close() catch {};
        var batch = try nested_cursor.fetch(1);
        defer batch.deinit();
        try std.testing.expect(batch.next());
        try std.testing.expectEqual(9, try batch.get(i32, 1));
        try nested_cursor.close();
        try nested.close();
    }
    // The child's successful commands must not poison an older parent frame,
    // its prepared plan, its existing cursor, or explicit cleanup operations.
    var rows = try plan.query(.{}, .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(42, try rows.get(i32, 1));
    var batch = try cursor.fetch(1);
    defer batch.deinit();
    try std.testing.expect(batch.next());
    try std.testing.expectEqual(42, try batch.get(i32, 1));
    try cursor.close();
    try plan.close();
    var last = try parent.query("SELECT 42::int4", .{});
    defer last.deinit();
    try std.testing.expect(last.next());
    return last.get(i32, 1);
}

pub fn testTriggerNestedNativeRecoveryAndParentSessions() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_trigger_fault() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_invalid' LANGUAGE C;
        \\CREATE TEMP TABLE pgzx_trigger_fault(mode integer);
        \\CREATE TEMP TABLE pgzx_trigger_recovery_probe(n integer);
        \\CREATE TRIGGER fault BEFORE INSERT ON pgzx_trigger_fault FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_trigger_fault();
        \\CREATE FUNCTION pg_temp.pgzx_trigger_recover() RETURNS integer LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  BEGIN INSERT INTO pgzx_trigger_fault VALUES(17);
        \\  EXCEPTION WHEN invalid_text_representation THEN RETURN 9; END;
        \\  RAISE EXCEPTION 'expected nested trigger error';
        \\END $$;
        \\CREATE FUNCTION pg_temp.pgzx_trigger_log_recover() RETURNS trigger LANGUAGE plpgsql AS $$
        \\BEGIN PERFORM pg_temp.pgzx_trigger_recover(); RETURN NEW; END $$;
        \\CREATE TEMP TABLE IF NOT EXISTS pgzx_trigger_log(event text,timing text,level text,old_n integer,new_n integer);
        \\TRUNCATE pgzx_trigger_log;
        \\CREATE TRIGGER recover BEFORE INSERT ON pgzx_trigger_log FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_trigger_log_recover();
        \\CREATE FUNCTION pg_temp.pgzx_trigger_logger() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_trigger_log' LANGUAGE C;
        \\CREATE TEMP TABLE pgzx_trigger_recovered(v integer);
        \\CREATE TRIGGER logger AFTER INSERT ON pgzx_trigger_recovered FOR EACH ROW EXECUTE FUNCTION pg_temp.pgzx_trigger_logger();
        \\INSERT INTO pgzx_trigger_recovered VALUES(1);
    , .{});
    try std.testing.expectEqual(42, try recoveredParent());
    var rows = try s.query("SELECT (SELECT count(*) FROM pgzx_trigger_recovered),(SELECT count(*) FROM pgzx_trigger_log),(SELECT count(*) FROM pgzx_trigger_fault)", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(1, try rows.get(i64, 1));
    try std.testing.expectEqual(1, try rows.get(i64, 2));
    try std.testing.expectEqual(0, try rows.get(i64, 3));
}

comptime {
    sql.function("pgzx_trigger_parent_recovered", recoveredParent);
    sql.trigger("pgzx_trigger_change", change);
    sql.trigger("pgzx_generated_reads", generatedReads);
    sql.trigger("pgzx_trigger_edit", edit);
    sql.trigger("pgzx_trigger_delete", delete);
    sql.trigger("pgzx_trigger_log", log);
    sql.trigger("pgzx_trigger_old", readOld);
    sql.trigger("pgzx_trigger_new", readNew);
    sql.trigger("pgzx_trigger_write", writeNew);
    sql.trigger("pgzx_trigger_proceed", proceed);
    sql.trigger("pgzx_trigger_invalid", invalid);
    sql.function("pgzx_trigger_cleaned", wasCleaned);
    sql.function("pgzx_trigger_continued", didContinue);
}
