const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const Row = struct { id: i32, label: ?[]const u8 };

// Only receipts cross callback boundaries, never native data or decoded values.
var insert_calls: usize = 0;
var plain_calls: usize = 0;
var update_calls: usize = 0;
var delete_calls: usize = 0;
var stored_calls: usize = 0;
var virtual_calls: usize = 0;
var domain_calls: usize = 0;
var scalar_calls: usize = 0;

fn expectRow(value: ?Row, id: i32, label: ?[]const u8) !void {
    const row = value orelse return error.MissingTransitionRow;
    try std.testing.expectEqual(id, row.id);
    if (label) |text| try std.testing.expectEqualStrings(text, row.label.?) else try std.testing.expect(row.label == null);
}

fn insert(t: *sql.Trigger) !sql.TriggerAction {
    try std.testing.expectEqualStrings("new\"rows", t.newTableName().?);
    try std.testing.expect(t.oldTableName() == null);
    const tables = try t.connectTransitions();
    var finished = false;
    defer if (!finished) pgzx.spi.finish();
    try std.testing.expectError(error.SqlTriggerOperation, tables.oldRows(Row));
    try std.testing.expectError(error.SqlTypeMismatch, tables.newRows(i32));
    try std.testing.expectError(error.SqlTypeMismatch, tables.newRows(struct { id: i32, label: ?i32 }));
    try std.testing.expectError(error.SqlTypeMismatch, tables.newRows(struct { id: i32, label: ?[]const u8, extra: i32 }));
    var copied: ?[]const u8 = null;
    {
        var rows = try tables.newRows(Row);
        defer rows.deinit();
        var other = try tables.newRows(Row);
        defer other.deinit();
        if (insert_calls == 0) {
            const first = try rows.next();
            try expectRow(first, 1, "one");
            copied = first.?.label;
            try expectRow(try other.next(), 1, "one");
            try expectRow(try rows.next(), 2, null);
            try expectRow(try other.next(), 2, null);
        }
        try std.testing.expect((try rows.next()) == null);
        try std.testing.expect((try other.next()) == null);
        {
            const child = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            try std.testing.expectError(error.SPIWrongSession, tables.newRows(Row));
            try std.testing.expectError(error.SPIWrongSession, tables.session.query("SELECT 1", .{}));
            // Missing sides are rejected before even attempting SQL/frame access.
            try std.testing.expectError(error.SqlTriggerOperation, tables.oldRows(Row));
            var value = try child.queryTyped(i32, "SELECT 73::int4", .{});
            defer value.deinit();
            try std.testing.expectEqual(73, (try value.next()).?);
            var decoy = try child.queryTyped(Row, "SELECT * FROM \"new\"\"rows\"", .{});
            defer decoy.deinit();
            try expectRow(try decoy.next(), -1, "decoy");
            try std.testing.expect((try decoy.next()) == null);
        }
        var again = try tables.newRows(Row);
        defer again.deinit();
        if (insert_calls == 0) {
            try expectRow(try again.next(), 1, "one");
            try expectRow(try again.next(), 2, null);
        }
        try std.testing.expect((try again.next()) == null);
    }
    pgzx.spi.finish();
    finished = true;
    // queryTyped must reject the dead frame before touching its freed SQL text.
    try std.testing.expectError(error.SPIWrongSession, tables.newRows(Row));
    if (copied) |text| try std.testing.expectEqualStrings("one", text);
    // A second registration belongs to a fresh child, not the finished frame.
    {
        const second = try t.connectTransitions();
        defer pgzx.spi.finish();
        try std.testing.expectError(error.SPIWrongSession, tables.newRows(Row));
        var rows = try second.newRows(Row);
        defer rows.deinit();
        if (insert_calls == 0) {
            try expectRow(try rows.next(), 1, "one");
            try expectRow(try rows.next(), 2, null);
        }
        try std.testing.expect((try rows.next()) == null);
    }
    insert_calls += 1;
    return .proceed;
}

pub fn testTransitionQuotedAliasDroppedColumnEmptyShapeAndSessionLifetime() !void {
    insert_calls = 0;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.tt_probe() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_insert' LANGUAGE C;
        \\CREATE TEMP TABLE tt(id integer, removed text, label text);
        \\ALTER TABLE tt DROP COLUMN removed;
        \\CREATE TEMP TABLE "new""rows"(id int, label text);
        \\INSERT INTO "new""rows" VALUES(-1,'decoy');
        \\CREATE TRIGGER ins AFTER INSERT ON tt REFERENCING NEW TABLE AS "new""rows" FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_probe();
        \\INSERT INTO tt VALUES(1,'one'),(2,NULL);
        \\INSERT INTO tt SELECT 3,'three' WHERE false;
    , .{});
    try std.testing.expectEqual(2, insert_calls);
    var parent = try s.queryTyped(i32, "SELECT 42::int4", .{});
    defer parent.deinit();
    try std.testing.expectEqual(42, (try parent.next()).?);
}

fn plain(t: *sql.Trigger) !sql.TriggerAction {
    try std.testing.expect(t.oldTableName() == null and t.newTableName() == null);
    try std.testing.expectError(error.SqlTriggerOperation, t.connectTransitions());
    plain_calls += 1;
    return .proceed;
}

pub fn testTransitionUnavailableBeforeAndWithoutReferencing() !void {
    plain_calls = 0;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.tt_plain() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_plain' LANGUAGE C;
        \\CREATE TEMP TABLE tt_plain(id integer);
        \\CREATE TRIGGER b BEFORE INSERT ON tt_plain FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_plain();
        \\CREATE TRIGGER a AFTER INSERT ON tt_plain FOR EACH ROW EXECUTE FUNCTION pg_temp.tt_plain();
        \\CREATE TRIGGER s AFTER INSERT OR TRUNCATE ON tt_plain FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_plain();
        \\INSERT INTO tt_plain VALUES(1),(2);
        \\TRUNCATE tt_plain;
    , .{});
    try std.testing.expectEqual(5, plain_calls);
}

fn change(t: *sql.Trigger) !sql.TriggerAction {
    try std.testing.expectEqual(sql.Trigger.Level.row, t.level);
    try std.testing.expectEqualStrings("old_rows", t.oldTableName().?);
    const id = try t.old(i32, 1);
    const label = try t.old(?[]const u8, 2);
    if (t.event == .update) {
        if (id == 1) try std.testing.expectEqualStrings("one", label.?) else try std.testing.expect(label == null);
        try std.testing.expectEqualStrings(if (id == 1) "one!" else "nil!", (try t.new(?[]const u8, 2)).?);
    } else try std.testing.expectEqualStrings(if (id == 11) "one!" else "nil!", label.?);
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    var old = try tables.oldRows(Row);
    defer old.deinit();
    if (t.event == .update) {
        try std.testing.expectEqualStrings("new_rows", t.newTableName().?);
        try std.testing.expectEqual(id + 10, try t.new(i32, 1));
        try expectRow(try old.next(), 1, "one");
        try expectRow(try old.next(), 2, null);
        var new = try tables.newRows(Row);
        defer new.deinit();
        try expectRow(try new.next(), 11, "one!");
        try expectRow(try new.next(), 12, "nil!");
        try std.testing.expect((try new.next()) == null);
        update_calls += 1;
    } else {
        try std.testing.expectEqual(sql.Trigger.Event.delete, t.event);
        try std.testing.expect(t.newTableName() == null);
        try std.testing.expectError(error.SqlTriggerOperation, tables.newRows(Row));
        try expectRow(try old.next(), 11, "one!");
        try expectRow(try old.next(), 12, "nil!");
        delete_calls += 1;
    }
    try std.testing.expect((try old.next()) == null);
    return .proceed;
}

pub fn testTransitionAfterRowOldNewAndWholeBatch() !void {
    update_calls = 0;
    delete_calls = 0;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.tt_change() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_change' LANGUAGE C;
        \\CREATE TEMP TABLE tt_change(id integer,label text);
        \\INSERT INTO tt_change VALUES(1,'one'),(2,NULL);
        \\CREATE TRIGGER u AFTER UPDATE ON tt_change REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH ROW EXECUTE FUNCTION pg_temp.tt_change();
        \\CREATE TRIGGER d AFTER DELETE ON tt_change REFERENCING OLD TABLE AS old_rows FOR EACH ROW EXECUTE FUNCTION pg_temp.tt_change();
        \\UPDATE tt_change SET id=id+10,label=coalesce(label,'nil')||'!';
        \\DELETE FROM tt_change;
    , .{});
    try std.testing.expectEqual(2, update_calls);
    try std.testing.expectEqual(2, delete_calls);
    var rows = try s.queryTyped(i64, "SELECT count(*) FROM tt_change", .{});
    defer rows.deinit();
    try std.testing.expectEqual(0, (try rows.next()).?);
}

const Generated = struct { id: i32, g: i32 };
fn stored(t: *sql.Trigger) !sql.TriggerAction {
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    if (t.event != .insert) {
        var old = try tables.oldRows(Generated);
        defer old.deinit();
        const value = (try old.next()).?;
        try std.testing.expectEqual(if (t.event == .update) @as(i32, 2) else 7, value.id);
        try std.testing.expectEqual(if (t.event == .update) @as(i32, 4) else 14, value.g);
        try std.testing.expect((try old.next()) == null);
    }
    if (t.event != .delete) {
        var new = try tables.newRows(Generated);
        defer new.deinit();
        const value = (try new.next()).?;
        try std.testing.expectEqual(if (t.event == .insert) @as(i32, 2) else 7, value.id);
        try std.testing.expectEqual(if (t.event == .insert) @as(i32, 4) else 14, value.g);
        try std.testing.expect((try new.next()) == null);
    }
    stored_calls += 1;
    return .proceed;
}

fn virtual(t: *sql.Trigger) !sql.TriggerAction {
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    const Full = struct { id: i32, g: i32, v: ?i32 };
    if (t.event == .insert) {
        try std.testing.expectError(error.SqlTriggerOperation, tables.newRows(Full));
        var rows = try tables.session.queryTyped(Generated, "SELECT id,g FROM new_rows", .{});
        defer rows.deinit();
        const value = (try rows.next()).?;
        try std.testing.expectEqual(3, value.id);
        try std.testing.expectEqual(6, value.g);
        try std.testing.expect((try rows.next()) == null);
    } else {
        try std.testing.expectError(error.SqlTriggerOperation, tables.oldRows(Full));
        var rows = try tables.session.queryTyped(i32, "SELECT id FROM old_rows", .{});
        defer rows.deinit();
        try std.testing.expectEqual(3, (try rows.next()).?);
        try std.testing.expect((try rows.next()) == null);
    }
    virtual_calls += 1;
    return .proceed;
}

pub fn testTransitionStoredAndVirtualGeneratedColumns() !void {
    stored_calls = 0;
    virtual_calls = 0;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.tt_stored() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_stored' LANGUAGE C;
        \\CREATE TEMP TABLE tt_stored(id integer,g integer GENERATED ALWAYS AS (id*2) STORED);
        \\CREATE TRIGGER i AFTER INSERT ON tt_stored REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_stored();
        \\CREATE TRIGGER u AFTER UPDATE ON tt_stored REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_stored();
        \\CREATE TRIGGER d AFTER DELETE ON tt_stored REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_stored();
        \\INSERT INTO tt_stored(id) VALUES(2);
        \\UPDATE tt_stored SET id=7;
        \\DELETE FROM tt_stored;
    , .{});
    try std.testing.expectEqual(3, stored_calls);
    if (comptime pg.PG_VERSION_NUM >= 180000) {
        _ = try pgzx.spi.exec(
            \\CREATE FUNCTION pg_temp.tt_virtual() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_virtual' LANGUAGE C;
            \\CREATE TEMP TABLE tt_virtual(id integer,g integer GENERATED ALWAYS AS (id*2) STORED,v integer GENERATED ALWAYS AS (id*3) VIRTUAL);
            \\CREATE TRIGGER i AFTER INSERT ON tt_virtual REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_virtual();
            \\CREATE TRIGGER d AFTER DELETE ON tt_virtual REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_virtual();
            \\INSERT INTO tt_virtual(id) VALUES(3);
            \\DELETE FROM tt_virtual;
        , .{});
        try std.testing.expectEqual(2, virtual_calls);
    }
}

const Mood = sql.Enum(.{ .schema = "pgzx_tt", .name = "tt_mood" }, enum { ok, sad });
const OtherMood = sql.Enum(.{ .schema = "pgzx_tt", .name = "tt_other_mood" }, enum { ok, sad });
fn domain(t: *sql.Trigger) !sql.TriggerAction {
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    const DomainRow = struct { id: i32, mood: ?Mood };
    try std.testing.expectError(error.SqlTypeMismatch, tables.newRows(struct { id: i32, mood: ?OtherMood }));
    var rows = try tables.newRows(DomainRow);
    defer rows.deinit();
    if (domain_calls == 0) {
        const first = (try rows.next()).?;
        try std.testing.expectEqual(5, first.id);
        try std.testing.expect(first.mood.?.value == .ok);
        const second = (try rows.next()).?;
        try std.testing.expectEqual(6, second.id);
        try std.testing.expect(second.mood == null);
    }
    try std.testing.expect((try rows.next()) == null);
    domain_calls += 1;
    return .proceed;
}
fn scalar(t: *sql.Trigger) !sql.TriggerAction {
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    try std.testing.expectError(error.SqlTypeMismatch, tables.newRows(OtherMood));
    var rows = try tables.newRows(Mood);
    defer rows.deinit();
    if (scalar_calls == 0) try std.testing.expect((try rows.next()).?.value == .sad);
    try std.testing.expect((try rows.next()) == null);
    scalar_calls += 1;
    return .proceed;
}

pub fn testTransitionDomainsAndNamedScalarIdentityEvenWhenEmpty() !void {
    @import("fmgr.zig").requireDisposable() catch return error.SkipZigTest;
    domain_calls = 0;
    scalar_calls = 0;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\DO $tt$ BEGIN BEGIN
        \\CREATE SCHEMA pgzx_tt;
        \\CREATE TYPE pgzx_tt.tt_mood AS ENUM ('ok','sad');
        \\CREATE TYPE pgzx_tt.tt_other_mood AS ENUM ('ok','sad');
        \\CREATE DOMAIN pgzx_tt.tt_integer AS integer CHECK(VALUE>0);
        \\CREATE DOMAIN pgzx_tt.tt_mood_domain AS pgzx_tt.tt_mood;
        \\CREATE FUNCTION pg_temp.tt_domain() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_domain' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.tt_scalar() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_transition_scalar' LANGUAGE C;
        \\CREATE TEMP TABLE tt_domain(id pgzx_tt.tt_integer,mood pgzx_tt.tt_mood_domain);
        \\CREATE TEMP TABLE tt_scalar(mood pgzx_tt.tt_mood);
        \\CREATE TRIGGER i AFTER INSERT ON tt_domain REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_domain();
        \\CREATE TRIGGER i AFTER INSERT ON tt_scalar REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_scalar();
        \\INSERT INTO tt_domain VALUES(5,'ok'),(6,NULL);
        \\INSERT INTO tt_domain SELECT 7,'sad'::pgzx_tt.tt_mood WHERE false;
        \\INSERT INTO tt_scalar VALUES('sad');
        \\INSERT INTO tt_scalar SELECT 'ok'::pgzx_tt.tt_mood WHERE false;
        \\RAISE EXCEPTION SQLSTATE 'PT001';
        \\EXCEPTION WHEN SQLSTATE 'PT001' THEN NULL; END; END $tt$;
    , .{});
    try std.testing.expectEqual(2, domain_calls);
    try std.testing.expectEqual(2, scalar_calls);
}

pub fn testTransitionInvalidMetadataNeverReachesRegistration() !void {
    var data: pg.TriggerData = std.mem.zeroes(pg.TriggerData);
    var t = std.mem.zeroInit(sql.Trigger, .{ ._data = &data, ._generation = pgzx.err.errorGeneration() });
    try std.testing.expect(t.oldTableName() == null and t.newTableName() == null);
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    var metadata: pg.Trigger = std.mem.zeroes(pg.Trigger);
    data.tg_trigger = &metadata;
    var relation: pg.RelationData = std.mem.zeroes(pg.RelationData);
    data.tg_relation = &relation;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    relation.rd_att = try pgzx.err.wrap(pg.CreateTemplateTupleDesc, .{@as(c_int, 1)});
    defer pg.FreeTupleDesc(relation.rd_att);
    data.type = pg.T_TriggerData;
    data.tg_event = pg.TRIGGER_EVENT_INSERT;
    // Non-null poison store: every malformed case must fail before native use.
    data.tg_newtable = @ptrFromInt(0x1000);
    data.tg_trigger = null;
    try std.testing.expect(t.oldTableName() == null and t.newTableName() == null);
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    data.tg_trigger = &metadata;
    try std.testing.expect(t.newTableName() == null);
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    var alias = "new_rows".*;
    metadata.tgnewtable = &alias;
    data.tg_newtable = null;
    try std.testing.expect(t.newTableName() == null);
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    data.tg_newtable = @ptrFromInt(0x1000);
    inline for (.{ pg.TRIGGER_EVENT_BEFORE | pg.TRIGGER_EVENT_INSERT, pg.TRIGGER_EVENT_INSTEAD | pg.TRIGGER_EVENT_INSERT, pg.TRIGGER_EVENT_DELETE, pg.TRIGGER_EVENT_TRUNCATE }) |event| {
        data.tg_event = event;
        try std.testing.expect(t.newTableName() == null);
        try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    }
    data.tg_event = pg.TRIGGER_EVENT_INSERT;
    metadata.tgdeferrable = true;
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    metadata.tgdeferrable = false;
    metadata.tginitdeferred = true;
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    metadata.tginitdeferred = false;
    data.tg_event = pg.TRIGGER_EVENT_UPDATE;
    data.tg_oldtable = data.tg_newtable;
    metadata.tgoldtable = metadata.tgnewtable;
    try std.testing.expectError(error.SqlTriggerContext, t.connectTransitions());
    data.tg_oldtable = null;
    metadata.tgoldtable = null;
    t._generation +%= 1;
    try std.testing.expect(t.oldTableName() == null and t.newTableName() == null);
    try std.testing.expectError(error.PGErrorStack, t.connectTransitions());
    t._generation = pgzx.err.errorGeneration();
    data.tg_event = pg.TRIGGER_EVENT_INSERT;
    data.tg_newtable = null;
    metadata.tgnewtable = null;
    try std.testing.expectError(error.SqlTriggerOperation, t.connectTransitions());
}

const DataRow = struct { id: i32, n: ?i32 };
const Totals = struct {
    count: i64 = 0,
    ids: i64 = 0,
    sum: ?i64 = null,

    fn add(self: *@This(), row: DataRow) void {
        self.count += 1;
        self.ids += row.id;
        if (row.n) |n| self.sum = (self.sum orelse 0) + n;
    }
};

fn scan(tables: sql.Trigger.TransitionTables, new: bool) !Totals {
    var rows = if (new) try tables.newRows(DataRow) else try tables.oldRows(DataRow);
    defer rows.deinit();
    var result: Totals = .{};
    while (try rows.next()) |row| result.add(row);
    return result;
}

fn forwardScan(tables: sql.Trigger.TransitionTables, expected: Totals) !void {
    var plan = try tables.session.prepare(struct {}, "SELECT id,n FROM curr ORDER BY id");
    defer plan.close() catch {};
    var cursor = try plan.cursor(.{}, .{ .read_only = true });
    defer cursor.close() catch {};
    var result: Totals = .{};
    var last_id: ?i32 = null;
    while (true) {
        var batch = pgzx.spi.RowsOf(DataRow).init(try cursor.fetch(1));
        defer batch.deinit();
        const row = try batch.next();
        // Re-scan while the first fetch is alive; neither scan may consume the other.
        if (result.count == 0) try std.testing.expectEqualDeep(expected, try scan(tables, true));
        const value = row orelse break;
        if (last_id) |id| try std.testing.expect(value.id > id);
        last_id = value.id;
        result.add(value);
        try std.testing.expect((try batch.next()) == null);
    }
    try std.testing.expectEqualDeep(expected, result);
    try cursor.close();
    try plan.close();
}

fn receipt(t: *sql.Trigger, event: sql.Trigger.Event, nested: bool) !sql.TriggerAction {
    try std.testing.expectEqual(event, t.event);
    try std.testing.expectEqual(sql.Trigger.Timing.after, t.timing);
    try std.testing.expectEqual(sql.Trigger.Level.statement, t.level);
    if (event != .insert) try std.testing.expectEqualStrings("prev", t.oldTableName().?) else try std.testing.expect(t.oldTableName() == null);
    if (event != .delete) try std.testing.expectEqualStrings("curr", t.newTableName().?) else try std.testing.expect(t.newTableName() == null);
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    const old = if (event != .insert) try scan(tables, false) else Totals{};
    const new = if (event != .delete) try scan(tables, true) else Totals{};
    if (event != .delete) try forwardScan(tables, new);
    if (nested) {
        try std.testing.expectEqual(@as(isize, pg.SPI_OK_UPDATE), try pgzx.spi.exec("UPDATE tt_inner SET n=n+1000", .{}));
        try std.testing.expectEqualDeep(old, try scan(tables, false));
        try std.testing.expectEqualDeep(new, try scan(tables, true));
    }
    if (event == .update) {
        const Joined = struct { count: i64, a: ?i64, b: ?i64 };
        var rows = try tables.session.queryTyped(Joined, "SELECT count(*),sum(p.n),sum(c.n) FROM prev p JOIN curr c USING(id)", .{});
        defer rows.deinit();
        const sums = (try rows.next()) orelse return error.MissingTransitionJoin;
        try std.testing.expectEqual(old.count, sums.count);
        try std.testing.expectEqual(new.count, sums.count);
        try std.testing.expectEqual(old.sum, sums.a);
        try std.testing.expectEqual(new.sum, sums.b);
        try std.testing.expect((try rows.next()) == null);
    }
    const Params = struct { op: []const u8, old_sum: ?i64, new_sum: ?i64 };
    var log = try tables.session.prepare(Params, "INSERT INTO tt_log VALUES($1,$2,$3)");
    defer log.close() catch {};
    const op = if (nested) "OUTER" else switch (event) {
        .insert => "INSERT",
        .update => "UPDATE",
        .delete => "DELETE",
        .truncate => unreachable,
    };
    try std.testing.expectEqual(@as(isize, pg.SPI_OK_INSERT), try log.exec(.{ .op = op, .old_sum = old.sum, .new_sum = new.sum }, .{}));
    try log.close();
    var recovered = try tables.session.queryTyped(i32, "SELECT 42::int4", .{});
    defer recovered.deinit();
    try std.testing.expectEqual(42, (try recovered.next()).?);
    return .proceed;
}

fn receiptInsert(t: *sql.Trigger) !sql.TriggerAction {
    return receipt(t, .insert, false);
}
fn receiptUpdate(t: *sql.Trigger) !sql.TriggerAction {
    return receipt(t, .update, false);
}
fn receiptDelete(t: *sql.Trigger) !sql.TriggerAction {
    return receipt(t, .delete, false);
}
fn receiptNested(t: *sql.Trigger) !sql.TriggerAction {
    return receipt(t, .update, true);
}

// Only scalar test receipts survive errors; all native resources stay on the stack.
var fault_mode: i32 = 0;
var fault_cleaned = false;
var fault_resumed = false;
fn failure(mode: i32) void {
    fault_mode = mode;
    fault_cleaned = false;
    fault_resumed = false;
}
fn cleaned() bool {
    return fault_cleaned;
}
fn resumed() bool {
    return fault_resumed;
}
fn fault(t: *sql.Trigger) !sql.TriggerAction {
    defer fault_cleaned = true;
    try std.testing.expectEqual(sql.Trigger.Event.insert, t.event);
    try std.testing.expect(t.oldTableName() == null);
    try std.testing.expectEqualStrings("curr", t.newTableName().?);
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    // Leave a reader, plan, cursor and fetched batch live across each failure.
    var rows = try tables.newRows(DataRow);
    defer rows.deinit();
    var plan = try tables.session.prepare(struct {}, "SELECT id,n FROM curr ORDER BY id");
    defer plan.close() catch {};
    var cursor = try plan.cursor(.{}, .{});
    defer cursor.close() catch {};
    var batch = pgzx.spi.RowsOf(DataRow).init(try cursor.fetch(1));
    defer batch.deinit();
    switch (fault_mode) {
        0 => {
            var missing = try tables.oldRows(DataRow);
            defer missing.deinit();
        },
        1 => {
            var width = try tables.newRows(i32);
            defer width.deinit();
        },
        2 => {
            var oid = try tables.newRows(struct { id: i32, n: ?[]const u8 });
            defer oid.deinit();
        },
        3 => {
            var required = try tables.newRows(struct { id: i32, n: i32 });
            defer required.deinit();
            _ = try required.next();
        },
        4 => _ = try pgzx.spi.exec("SELECT 1/0", .{}),
        5, 6, 7 => {
            try std.testing.expectError(error.PGErrorStack, tables.session.query("SELECT 1/0", .{}));
            if (fault_mode == 6) return error.TransitionCallbackFailed;
            if (fault_mode == 7) {
                var attempted = try tables.newRows(DataRow);
                defer attempted.deinit();
                fault_resumed = true;
            }
            // Neither success nor a different Zig error may hide the pending 22012.
            return .proceed;
        },
        8 => {
            // SPI has attached the query environment but has not started the
            // portal when it rejects writes in a read-only cursor.
            var write = try tables.session.prepare(struct {}, "INSERT INTO pg_temp.tt_sink VALUES (2) RETURNING n");
            defer write.close() catch {};
            var rejected = try write.cursor(.{}, .{ .read_only = true });
            defer rejected.close() catch {};
            return error.ExpectedReadOnlyRejection;
        },
        else => return error.InvalidTransitionFaultMode,
    }
    return .proceed;
}

fn insertWithLiveRows() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    // The trigger's frame is still on top when this defer runs. CI checks
    // that PostgreSQL never gets the wrong frame's tuple table to release.
    var rows = try s.query("SELECT 42", .{});
    defer rows.deinit();
    _ = try pgzx.spi.exec("INSERT INTO pg_temp.tt_open VALUES (1, 42)", .{});
}

pub fn testTransitionCursorOpenPreservesErrorAndOuterSession() !void {
    const outer = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    failure(8);
    defer failure(0);
    _ = try pgzx.spi.exec(
        \\CREATE TEMP TABLE tt_sink(n integer);
        \\CREATE TEMP TABLE tt_open(id integer, n integer);
        \\CREATE FUNCTION pg_temp.tt_open_fault() RETURNS trigger AS '$libdir/pgzx_unit','pgzx_tt_fault' LANGUAGE C;
        \\CREATE TRIGGER ins AFTER INSERT ON tt_open REFERENCING NEW TABLE AS curr
        \\  FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.tt_open_fault();
        \\CREATE FUNCTION pg_temp.tt_insert_live() RETURNS void AS '$libdir/pgzx_unit','pgzx_tt_insert_live' LANGUAGE C;
        \\DO $$ BEGIN
        \\  PERFORM pg_temp.tt_insert_live();
        \\  RAISE EXCEPTION 'expected read-only violation';
        \\EXCEPTION WHEN SQLSTATE '0A000' THEN NULL; END $$;
    , .{});
    try std.testing.expect(fault_cleaned);
    var rows = try outer.queryTyped(bool,
        \\SELECT NOT EXISTS (SELECT FROM tt_open) AND NOT EXISTS (SELECT FROM tt_sink)
        \\ AND NOT EXISTS (SELECT FROM pg_cursors WHERE statement LIKE 'INSERT INTO pg_temp.tt_sink%')
    , .{});
    defer rows.deinit();
    try std.testing.expect((try rows.next()).?);
}

comptime {
    sql.trigger("pgzx_tt_insert", receiptInsert);
    sql.trigger("pgzx_tt_update", receiptUpdate);
    sql.trigger("pgzx_tt_delete", receiptDelete);
    sql.trigger("pgzx_tt_nested", receiptNested);
    sql.trigger("pgzx_tt_fault", fault);
    sql.function("pgzx_tt_insert_live", insertWithLiveRows);
    sql.function("pgzx_tt_failure", failure);
    sql.function("pgzx_tt_cleaned", cleaned);
    sql.function("pgzx_tt_resumed", resumed);
    sql.trigger("pgzx_transition_insert", insert);
    sql.trigger("pgzx_transition_plain", plain);
    sql.trigger("pgzx_transition_change", change);
    sql.trigger("pgzx_transition_stored", stored);
    sql.trigger("pgzx_transition_virtual", virtual);
    sql.trigger("pgzx_transition_domain", domain);
    sql.trigger("pgzx_transition_scalar", scalar);
}
