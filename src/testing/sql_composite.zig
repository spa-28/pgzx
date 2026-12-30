const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");

const Pair = sql.Composite(.{ .schema = "a", .name = "pair" }, struct { n: ?i32, t: ?[]const u8 });
const Box = sql.Composite(.{ .schema = "a", .name = "box" }, struct { pair: ?Pair });
const Mood = sql.Enum(.{ .schema = "a", .name = "mood" }, enum { ok, sad });
const Basket = sql.Composite(.{ .schema = "a", .name = "basket" }, struct {
    pair: ?Pair,
    mood: ?Mood,
    texts: ?sql.Array([]const u8),
    bytes: ?sql.Bytea,
    json: ?sql.Jsonb,
    number: ?sql.Numeric,
});
const Baskets = sql.Array(Basket);

fn setup() !void {
    _ = try pgzx.spi.exec("CREATE SCHEMA a; CREATE SCHEMA b; " ++
        "CREATE TYPE a.pair AS (n integer,t text); CREATE TYPE b.pair AS (n integer,t text); " ++
        "CREATE TYPE a.mood AS ENUM ('ok','sad'); " ++
        "CREATE TYPE a.basket AS (pair a.pair,mood a.mood,texts text[],bytes bytea,json jsonb,number numeric)", .{});
}
fn cleanup() void {
    _ = pgzx.spi.exec("DROP SCHEMA a CASCADE; DROP SCHEMA b CASCADE", .{}) catch {};
}

pub fn testCompositeAllNullFieldsAreNotSqlNull() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA a; CREATE TYPE a.pair AS (n integer,t text)", .{});
    defer _ = pgzx.spi.exec("DROP SCHEMA a CASCADE", .{}) catch {};
    var rows = try s.query("SELECT ROW(NULL,NULL)::a.pair, NULL::a.pair", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const present = (try rows.get(?Pair, 1)).?;
    try std.testing.expect(present.value.n == null and present.value.t == null);
    try std.testing.expect((try rows.get(?Pair, 2)) == null);
}

pub fn testCompositeExactStructureBeforeNullAndHeaderAccess() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    const oid = try codec.resolve(Pair);
    const absent = pg.NullableDatum{ .value = 0, .isnull = true };
    var rows = try s.query("SELECT NULL::b.pair, ROW(7,'wrong')::b.pair", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectError(error.SqlTypeMismatch, rows.get(?Pair, 1));
    const Other = sql.Composite(.{ .schema = "b", .name = "pair" }, Pair.RowType);
    const wrong_header = try codec.encode(Other, .{ .value = .{ .n = 7, .t = "wrong" } }, try codec.resolve(Other), pg.CurrentMemoryContext);
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(Pair, wrong_header, oid, .argument));
    inline for (.{ "ALTER TYPE a.pair RENAME ATTRIBUTE t TO label", "ALTER TYPE a.pair ALTER ATTRIBUTE n TYPE bigint", "ALTER TYPE a.pair DROP ATTRIBUTE t", "ALTER TYPE a.pair ADD ATTRIBUTE extra integer" }) |ddl| {
        _ = try pgzx.spi.exec(ddl, .{});
        try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Pair));
        try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(sql.Array(Pair)));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Pair, absent, oid, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?Pair, null, oid, pg.CurrentMemoryContext));
        _ = try pgzx.spi.exec("DROP TYPE a.basket; DROP TYPE a.pair; CREATE TYPE a.pair AS (n integer,t text); " ++
            "CREATE TYPE a.basket AS (pair a.pair,mood a.mood,texts text[],bytes bytea,json jsonb,number numeric)", .{});
    }
    inline for (.{
        .{ "reordered", "t text,n integer" },
        .{ "renamed", "n integer,label text" },
        .{ "limited", "n integer,t varchar(3)" },
        .{ "numeric_limit", "n integer,t numeric(3,0)" },
    }) |e| {
        _ = try pgzx.spi.exec("CREATE TYPE a." ++ e[0] ++ " AS (" ++ e[1] ++ ")", .{});
        const Bad = sql.Composite(.{ .schema = "a", .name = e[0] }, if (std.mem.eql(u8, e[0], "numeric_limit")) struct { n: ?i32, t: ?sql.Numeric } else Pair.RowType);
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Bad, absent, pg.INT4OID, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(sql.Array(Bad)));
    }
    const Missing = sql.Composite(.{ .schema = "a", .name = "missing" }, Pair.RowType);
    const WrongCategory = sql.Composite(.{ .schema = "a", .name = "mood" }, Pair.RowType);
    try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Missing));
    try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(WrongCategory));
    const Renamed = sql.Composite(.{ .schema = "a", .name = "pair" }, struct { n: ?i32, label: ?[]const u8 });
    try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Renamed));
}

pub fn testCompositePreparedParametersAndStaleIdentity() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    var plan = try s.prepare(struct { pair: ?Pair }, "SELECT $1");
    defer plan.close() catch {};
    var rows = try plan.query(.{ .pair = .{ .value = .{ .n = 42, .t = "literal" } } }, .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const pair = try rows.get(Pair, 1);
    try std.testing.expectEqual(42, pair.value.n.?);
    try std.testing.expectEqualStrings("literal", pair.value.t.?);
    var scanned: Pair = undefined;
    try rows.scan(.{&scanned});
    try std.testing.expectEqual(42, scanned.value.n.?);
    var null_rows = try plan.query(.{ .pair = null }, .{});
    defer null_rows.deinit();
    try std.testing.expect(null_rows.next());
    try std.testing.expect((try null_rows.get(?Pair, 1)) == null);
    _ = try pgzx.spi.exec("DROP TYPE a.basket; DROP TYPE a.pair; CREATE TYPE a.pair AS (n integer,t text)", .{});
    try std.testing.expectError(error.SqlTypeMismatch, plan.query(.{ .pair = null }, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, plan.query(.{ .pair = pair }, .{}));
}

pub fn testCompositeNestedCopiesSurviveAdvanceAndSpiFinish() !void {
    const destination = pg.CurrentMemoryContext;
    var copied: Baskets = undefined;
    var promoted: Baskets = undefined;
    var field_copy: Basket = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        try setup();
        _ = try pgzx.spi.exec("CREATE TABLE a.toasted(v a.basket[]); ALTER TABLE a.toasted ALTER v SET STORAGE EXTERNAL; " ++
            "INSERT INTO a.toasted VALUES (ARRAY[ROW(ROW(7,repeat('z',65536))::a.pair,'sad','[0:2]={first,NULL,last}'::text[],decode('00ff00','hex'),'{\"x\":1}',9007199254740993.0100)::a.basket,NULL])", .{});
        var rows = try s.query("SELECT v FROM a.toasted UNION ALL SELECT v FROM a.toasted", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        const borrowed = try rows.getBorrowed(Baskets, 1);
        const nested = borrowed.elements[0].?;
        copied = try rows.get(Baskets, 1);
        {
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            promoted = try borrowed.copy();
            field_copy = try nested.copy();
        }
        try std.testing.expect(promoted.elements.ptr != borrowed.elements.ptr);
        try std.testing.expect(field_copy.value.pair.?.value.t.?.ptr != nested.value.pair.?.value.t.?.ptr);
        try std.testing.expect(field_copy.value.texts.?.elements.ptr != nested.value.texts.?.elements.ptr);
        try std.testing.expect(field_copy.value.bytes.?.ptr != nested.value.bytes.?.ptr);
        try std.testing.expect(field_copy.value.json.?.ptr != nested.value.json.?.ptr);
        try std.testing.expect(field_copy.value.number.?.ptr != nested.value.number.?.ptr);
        try std.testing.expect(rows.next());
        try std.testing.expectError(error.BorrowedResult, codec.encode(Baskets, borrowed, try codec.resolve(Baskets), destination));
        try std.testing.expectError(error.BorrowedResult, codec.encode(Basket, nested, try codec.resolve(Basket), destination));
    }
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    defer cleanup();
    inline for (.{ copied, promoted }) |value| {
        const basket = value.elements[0].?;
        try std.testing.expect(value.elements[1] == null);
        try std.testing.expectEqual(7, basket.value.pair.?.value.n.?);
        const text = basket.value.pair.?.value.t.?;
        try std.testing.expectEqual(65536, text.len);
        for (text) |ch| try std.testing.expectEqual(@as(u8, 'z'), ch);
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(text.ptr)));
        try std.testing.expect(basket.value.mood.?.value == .sad);
        try std.testing.expectEqualSlices(i32, &.{0}, basket.value.texts.?.lower_bounds);
        try std.testing.expectEqualStrings("first", basket.value.texts.?.elements[0].?);
        try std.testing.expect(basket.value.texts.?.elements[1] == null);
        try std.testing.expectEqualStrings("last", basket.value.texts.?.elements[2].?);
        try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, basket.value.bytes.?.bytes());
        try std.testing.expectEqualStrings("{\"x\": 1}", try basket.value.json.?.toText());
        try std.testing.expectEqualStrings("9007199254740993.0100", try basket.value.number.?.toText());
        var plan = try s.prepare(struct { baskets: Baskets }, "SELECT $1");
        defer plan.close() catch {};
        var rows = try plan.query(.{ .baskets = value }, .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectEqualStrings("last", (try rows.get(Baskets, 1)).elements[0].?.value.texts.?.elements[2].?);
    }
    try std.testing.expectEqualStrings("last", field_copy.value.texts.?.elements[2].?);
}

var entered: i32 = 0;
fn calls() i32 {
    return entered;
}
fn echo(pair: ?Pair) ?Pair {
    entered += 1;
    return pair;
}
fn emit(out: *sql.SetOf(Pair), pair: Pair) !void {
    entered += 1;
    try out.put(pair);
    try out.put(.{ .value = .{ .n = 9, .t = "second" } });
}
fn empty(_: *sql.SetOf(Pair)) void {
    entered += 1;
}
fn emitField(out: *sql.SetOf(struct { pair: ?Pair, ordinal: i32 }), pair: ?Pair) !void {
    entered += 1;
    try out.put(.{ .pair = pair, .ordinal = 1 });
    try out.put(.{ .pair = null, .ordinal = 2 });
}
fn oneField(out: *sql.SetOf(struct { pair: ?Pair }), pair: ?Pair) !void {
    entered += 1;
    try out.put(.{ .pair = pair });
}
fn basketEcho(value: ?Basket) ?Basket {
    entered += 1;
    return value;
}
fn expired() !Pair {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT ROW(7,'expired')::a.pair", .{});
    defer rows.deinit();
    if (!rows.next()) return error.MissingRow;
    const value = try rows.getBorrowed(Pair, 1);
    _ = rows.next();
    return value;
}
fn optionalSet(out: *sql.SetOf(?Pair), pair: ?Pair) !void {
    try out.put(pair);
}
fn borrowedSet(out: *sql.SetOf(Pair)) !void {
    try out.put(try expired());
}
fn changedSet(out: *sql.SetOf(?Pair), mode: i32) !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(if (mode == 0) "ALTER TYPE a.pair RENAME ATTRIBUTE t TO label" else "ALTER TYPE a.pair RENAME TO old_pair; CREATE TYPE a.pair AS (n integer,t text)", .{});
    try out.put(null);
}
fn nestedChangedSet(out: *sql.SetOf(?Box), change: bool) !void {
    if (change) {
        _ = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec(
            \\DO $$
            \\DECLARE outer_oid oid := 'a.box'::regtype; child_oid oid := 'a.pair'::regtype;
            \\BEGIN
            \\  ALTER TYPE a.pair RENAME TO old_pair;
            \\  CREATE TYPE a.pair AS (n integer,t text);
            \\  ALTER TYPE a.box ALTER ATTRIBUTE pair TYPE a.pair;
            \\  IF 'a.box'::regtype::oid <> outer_oid OR 'a.pair'::regtype::oid = child_oid THEN
            \\    RAISE EXCEPTION 'nested replacement did not preserve outer OID and replace child OID';
            \\  END IF;
            \\END $$;
        , .{});
        return out.put(null); // The stale descriptor must be rejected before the NULL.
    }
    try out.put(.{ .value = .{ .pair = .{ .value = .{ .n = 7, .t = "first" } } } });
    try out.put(.{ .value = .{ .pair = null } });
}
comptime {
    sql.function("pgzx_composite_calls", calls);
    sql.function("pgzx_composite_echo", echo);
    sql.function("pgzx_composite_basket", basketEcho);
    sql.setFunction("pgzx_composite_set", emit);
    sql.setFunction("pgzx_composite_empty", empty);
    sql.setFunction("pgzx_composite_field", emitField);
    sql.setFunction("pgzx_composite_one_field", oneField);
    sql.setFunction("pgzx_composite_optional", optionalSet);
    sql.setFunction("pgzx_composite_changed", changedSet);
    sql.setFunction("pgzx_composite_nested_changed", nestedChangedSet);
    sql.setFunction("pgzx_composite_borrowed_set", borrowedSet);
    sql.function("pgzx_composite_expired", expired);
}

pub fn testCompositeSetExpandsNamedResultButNotCompositeFields() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    _ = try pgzx.spi.exec("CREATE FUNCTION a.emit(a.pair) RETURNS SETOF a.pair AS '$libdir/pgzx_unit','pgzx_composite_set' LANGUAGE C; " ++
        "CREATE FUNCTION a.empty() RETURNS SETOF a.pair AS '$libdir/pgzx_unit','pgzx_composite_empty' LANGUAGE C; " ++
        "CREATE FUNCTION a.field(a.pair) RETURNS TABLE(pair a.pair,ordinal integer) AS '$libdir/pgzx_unit','pgzx_composite_field' LANGUAGE C; " ++
        "CREATE FUNCTION a.one_field(a.pair) RETURNS TABLE(pair a.pair) AS '$libdir/pgzx_unit','pgzx_composite_one_field' LANGUAGE C", .{});
    var rows = try s.query("SELECT (SELECT array_agg(n ORDER BY n) FROM a.emit(ROW(7,'first'))), " ++
        "(SELECT array_agg(t ORDER BY n) FROM a.emit(ROW(7,'first'))), (SELECT count(*) FROM a.empty()), " ++
        "(SELECT count(*) FROM (SELECT a.emit(ROW(7,'first')) AS pair) t WHERE (pair).n IN (7,9)), " ++
        "(SELECT (pair).t FROM a.field(ROW(7,'first')) WHERE ordinal=1), " ++
        "(SELECT n FROM a.one_field(ROW(7,'first')))", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqualSlices(?i32, &.{ 7, 9 }, (try rows.get(sql.Array(i32), 1)).elements);
    const labels = (try rows.get(sql.Array([]const u8), 2)).elements;
    try std.testing.expectEqualStrings("first", labels[0].?);
    try std.testing.expectEqualStrings("second", labels[1].?);
    try std.testing.expectEqual(0, try rows.get(i64, 3));
    try std.testing.expectEqual(2, try rows.get(i64, 4));
    try std.testing.expectEqualStrings("first", try rows.get([]const u8, 5));
    try std.testing.expectEqual(7, try rows.get(i32, 6));
    _ = try pgzx.spi.exec("CREATE FUNCTION a.one_record(a.pair) RETURNS SETOF record AS '$libdir/pgzx_unit','pgzx_composite_one_field' LANGUAGE C; " ++
        "CREATE FUNCTION a.optional(a.pair) RETURNS SETOF a.pair AS '$libdir/pgzx_unit','pgzx_composite_optional' LANGUAGE C", .{});
    var record = try s.query("SELECT pair FROM a.one_record(ROW(NULL,NULL)) AS r(pair a.pair)", .{});
    defer record.deinit();
    try std.testing.expect(record.next());
    const present = (try record.get(?Pair, 1)).?;
    try std.testing.expect(present.value.n == null and present.value.t == null);
    // A materialized tuple can have NULL fields but cannot itself be SQL NULL.
    _ = try pgzx.spi.exec(
        \\DO $$ BEGIN
        \\  BEGIN PERFORM a.optional(NULL); RAISE EXCEPTION 'NULL composite became an all-NULL tuple';
        \\  EXCEPTION WHEN SQLSTATE '22004' THEN NULL; END;
        \\  BEGIN PERFORM * FROM a.one_field(NULL); RAISE EXCEPTION 'NULL expanded OUT became an all-NULL tuple';
        \\  EXCEPTION WHEN SQLSTATE '22004' THEN NULL; END;
        \\END $$;
    , .{});
    var optional = try s.query("SELECT (SELECT n FROM a.optional(ROW(7,'first'))), " ++
        "(SELECT p::text FROM (SELECT a.optional(ROW(NULL,NULL)) p) v), " ++
        "(SELECT array_agg(pair::text) IS NOT DISTINCT FROM ARRAY[NULL]::text[] FROM a.one_record(NULL) AS r(pair a.pair))", .{});
    defer optional.deinit();
    try std.testing.expect(optional.next());
    try std.testing.expectEqual(7, try optional.get(i32, 1));
    try std.testing.expectEqualStrings("(,)", try optional.get([]const u8, 2));
    try std.testing.expect(try optional.get(bool, 3));
}

pub fn testCompositeDetoastsRecordsAndAcceptsOlderPhysicalRows() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    _ = try pgzx.spi.exec("CREATE TABLE a.records(v a.pair); ALTER TABLE a.records ALTER v SET STORAGE EXTERNAL; " ++
        "INSERT INTO a.records VALUES(ROW(7,repeat('z',65536)))", .{});
    {
        var rows = try s.query("SELECT v FROM a.records", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        const value = try rows.get(Pair, 1);
        try std.testing.expectEqual(65536, value.value.t.?.len);
        try std.testing.expectEqual(@as(u8, 'z'), value.value.t.?[65535]);
        const borrowed = try rows.getBorrowed(Pair, 1);
        try std.testing.expectEqual(65536, borrowed.value.t.?.len);
        try std.testing.expect(borrowed.origin == .borrowed);
    }
    _ = try pgzx.spi.exec("ALTER TYPE a.pair ADD ATTRIBUTE extra text", .{});
    const Extended = sql.Composite(.{ .schema = "a", .name = "pair" }, struct { n: ?i32, t: ?[]const u8, extra: ?[]const u8 });
    var rows = try s.query("SELECT v FROM a.records", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const old = try rows.get(Extended, 1);
    try std.testing.expectEqual(7, old.value.n.?);
    try std.testing.expectEqual(65536, old.value.t.?.len);
    try std.testing.expect(old.value.extra == null);
}
