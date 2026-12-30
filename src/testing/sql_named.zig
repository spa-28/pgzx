const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");

const Mood = sql.Enum(.{ .schema = "a", .name = "mood" }, enum(u8) { sad = 7, ok = 1 });
const OtherMood = sql.Enum(.{ .schema = "b", .name = "mood" }, enum { ok, sad });
const Moods = sql.Array(Mood);

fn setup() !void {
    _ = try pgzx.spi.exec("CREATE SCHEMA a; CREATE SCHEMA b; " ++
        "CREATE TYPE a.mood AS ENUM ('ok','sad','surprised'); CREATE TYPE b.mood AS ENUM ('sad','ok'); " ++
        "CREATE DOMAIN a.mood_domain AS a.mood; CREATE DOMAIN b.mood_domain AS b.mood", .{});
}

fn cleanup() void {
    _ = pgzx.spi.exec("SET LOCAL search_path TO public; DROP SCHEMA a CASCADE; DROP SCHEMA b CASCADE", .{}) catch {};
}

pub fn testNamedIdentityBeforeNullAndSearchPath() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    const oid = try codec.resolve(Mood);
    try std.testing.expect(oid != try codec.resolve(OtherMood));
    try std.testing.expect((comptime sql.describe(Mood).?).sameType(comptime sql.describe(?Mood).?));
    try std.testing.expect(!(comptime sql.describe(Mood).?).sameType(comptime sql.describe(OtherMood).?));
    try std.testing.expect(!(comptime sql.describe(Mood).?).sameType(comptime sql.describe(Moods).?));
    try std.testing.expect(!(comptime sql.describe(Moods).?).sameType(comptime sql.describe(sql.Array(OtherMood)).?));
    const ExtensionMood = sql.Enum(.{ .extension = "a", .name = "mood" }, enum { ok, sad });
    try std.testing.expect(!(comptime sql.describe(Mood).?).sameType(comptime sql.describe(ExtensionMood).?));
    inline for (.{ "a,b,public", "b,a,public" }) |path| {
        _ = try pgzx.spi.exec("SET LOCAL search_path TO " ++ path, .{});
        var rows = try s.query("SELECT NULL::b.mood, 'sad'::a.mood, NULL::a.mood, 'ok'::a.mood", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectError(error.SqlTypeMismatch, rows.get(?Mood, 1));
        try std.testing.expectError(error.SqlTypeMismatch, rows.getBorrowed(?Mood, 1));
        try std.testing.expectEqual(@as(@TypeOf(@as(Mood, undefined).value), .sad), (try rows.get(Mood, 2)).value);
        try std.testing.expect((try rows.get(?Mood, 3)) == null);
        var absent: ?OtherMood = undefined;
        var record: struct { value: Mood, absent: ?Mood, last: Mood } = undefined;
        try rows.scan(.{ &absent, &record });
        try std.testing.expect(absent == null);
        try std.testing.expect(record.value.value == .sad and record.absent == null and record.last.value == .ok);
        try std.testing.expectEqual(oid, try codec.resolve(Mood));
    }
    var unknown = try s.query("SELECT 'surprised'::a.mood", .{});
    defer unknown.deinit();
    try std.testing.expect(unknown.next());
    try std.testing.expectError(error.UnknownEnumLabel, unknown.get(Mood, 1));
    const base = try codec.resolve(Mood);
    var domains = try s.query("SELECT 'a.mood_domain'::regtype::oid, 'b.mood_domain'::regtype::oid", .{});
    defer domains.deinit();
    try std.testing.expect(domains.next());
    const domain = (try domains.get(sql.Oid, 1)).value;
    try std.testing.expect(try codec.accepts(Mood, domain));
    try std.testing.expect(!try codec.accepts(Mood, (try domains.get(sql.Oid, 2)).value));
    const nd = try codec.encode(Mood, .{ .value = .sad }, base, pg.CurrentMemoryContext);
    try std.testing.expect((try codec.decode(Mood, nd, domain, .argument)).value == .sad);
    try std.testing.expect((try codec.decode(?Mood, .{ .value = 0, .isnull = true }, domain, .argument)) == null);
    try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?Mood, null, domain, pg.CurrentMemoryContext));
}

pub fn testNamedPreparedScalarArraysAndStaleIdentity() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    const Params = struct { mood: ?Mood };
    const ArrayParams = struct { moods: ?Moods };
    var plan = try s.prepare(Params, "SELECT $1");
    defer plan.close() catch {};
    var arrays = try s.prepare(ArrayParams, "SELECT $1");
    defer arrays.close() catch {};
    const values = try Moods.init(&.{3}, &.{-2}, &.{ .{ .value = .sad }, null, .{ .value = .ok } });
    {
        var rows = try plan.query(.{ .mood = .{ .value = .sad } }, .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expect((try rows.get(Mood, 1)).value == .sad);
        var scalar: Mood = undefined;
        try rows.scan(.{&scalar});
        try std.testing.expect(scalar.value == .sad);
    }
    var retained: Moods = undefined;
    {
        var rows = try arrays.query(.{ .moods = values }, .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        retained = try (try rows.getBorrowed(Moods, 1)).copy();
        var scalar: Moods = undefined;
        try rows.scan(.{&scalar});
        try std.testing.expect(scalar.elements[0].?.value == .sad);
        try std.testing.expectEqualSlices(i32, &.{-2}, retained.lower_bounds);
        try std.testing.expect(retained.elements[0].?.value == .sad and retained.elements[1] == null and retained.elements[2].?.value == .ok);
    }
    var wrong = try s.query("SELECT NULL::b.mood[], ARRAY['surprised']::a.mood[]", .{});
    defer wrong.deinit();
    try std.testing.expect(wrong.next());
    try std.testing.expectError(error.SqlTypeMismatch, wrong.get(?Moods, 1));
    try std.testing.expectError(error.UnknownEnumLabel, wrong.get(Moods, 2));
    _ = try pgzx.spi.exec("DROP DOMAIN a.mood_domain; DROP TYPE a.mood; CREATE TYPE a.mood AS ENUM ('ok','sad')", .{});
    try std.testing.expectError(error.SqlTypeMismatch, plan.query(.{ .mood = null }, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, plan.query(.{ .mood = .{ .value = .ok } }, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, plan.cursor(.{ .mood = null }, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, arrays.query(.{ .moods = null }, .{}));
    try std.testing.expectError(error.SqlTypeMismatch, arrays.query(.{ .moods = values }, .{}));
    var fresh = try s.prepare(Params, "SELECT $1");
    defer fresh.close() catch {};
    var fresh_arrays = try s.prepare(ArrayParams, "SELECT $1");
    defer fresh_arrays.close() catch {};
    var rows = try fresh.query(.{ .mood = .{ .value = .ok } }, .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect((try rows.get(Mood, 1)).value == .ok);
    var array_rows = try fresh_arrays.query(.{ .moods = retained }, .{});
    defer array_rows.deinit();
    try std.testing.expect(array_rows.next());
    try std.testing.expect((try array_rows.get(Moods, 1)).elements[0].?.value == .sad);
}

pub fn testNamedCategoryLayoutAndExtensionOwnership() !void {
    // Opt in before any DDL: this fixture changes plpgsql membership.
    const disposable = pg.getenv("PGZX_TEST_DISPOSABLE");
    if (disposable == null or !std.mem.eql(u8, std.mem.span(disposable), "1")) return error.SkipZigTest;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    _ = try pgzx.spi.exec("CREATE TYPE a.plain AS (n integer); CREATE TYPE a.shell", .{});
    inline for (.{ "plain", "shell", "absent" }) |name| {
        const Bad = sql.Enum(.{ .schema = "a", .name = name }, enum { ok });
        try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Bad));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Bad, .{ .value = 0, .isnull = true }, pg.INT4OID, .argument));
    }
    const Missing = sql.Enum(.{ .schema = "pgzx_missing_schema", .name = "mood" }, enum { ok });
    try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Missing));
    const AbsentExtension = sql.Enum(.{ .extension = "pgzx_missing_extension", .name = "mood" }, enum { ok });
    try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(AbsentExtension));
    // plpgsql ships with every test cluster. Its namespace is resolved from the
    // extension catalog, not assumed or looked up through search_path.
    _ = try pgzx.spi.exec("CREATE TYPE pg_catalog.pgzx_owned_mood AS ENUM ('ok','sad')", .{});
    defer _ = pgzx.spi.exec("DROP TYPE pg_catalog.pgzx_owned_mood", .{}) catch {};
    const Owned = sql.Enum(.{ .extension = "plpgsql", .name = "pgzx_owned_mood" }, enum { ok, sad });
    try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Owned));
    _ = try pgzx.spi.exec("ALTER EXTENSION plpgsql ADD TYPE pg_catalog.pgzx_owned_mood", .{});
    defer _ = pgzx.spi.exec("ALTER EXTENSION plpgsql DROP TYPE pg_catalog.pgzx_owned_mood", .{}) catch {};
    const owned = try codec.resolve(Owned);
    var rows = try s.query("SELECT 'ok'::pg_catalog.pgzx_owned_mood", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect((try rows.get(Owned, 1)).value == .ok);
    try std.testing.expectEqual(owned, try codec.resolve(Owned));
    const OwnedArray = sql.Array(Owned);
    var plan = try s.prepare(struct { value: ?Owned }, "SELECT $1");
    defer plan.close() catch {};
    var arrays = try s.prepare(struct { value: ?OwnedArray }, "SELECT $1");
    defer arrays.close() catch {};
    const values = try OwnedArray.init(&.{2}, &.{1}, &.{ .{ .value = .sad }, null });
    var prepared = try arrays.query(.{ .value = values }, .{});
    defer prepared.deinit();
    try std.testing.expect(prepared.next());
    try std.testing.expect((try prepared.get(OwnedArray, 1)).elements[0].?.value == .sad);
    {
        _ = try pgzx.spi.exec("ALTER EXTENSION plpgsql DROP TYPE pg_catalog.pgzx_owned_mood", .{});
        defer _ = pgzx.spi.exec("ALTER EXTENSION plpgsql ADD TYPE pg_catalog.pgzx_owned_mood", .{}) catch {};
        try std.testing.expectError(error.SqlTypeMismatch, plan.query(.{ .value = null }, .{}));
        try std.testing.expectError(error.SqlTypeMismatch, plan.query(.{ .value = .{ .value = .ok } }, .{}));
        try std.testing.expectError(error.SqlTypeMismatch, arrays.query(.{ .value = null }, .{}));
        try std.testing.expectError(error.SqlTypeMismatch, arrays.query(.{ .value = values }, .{}));
    }
}

pub fn testNamedLayoutValidationBeforeNull() !void {
    // Opt in before any DDL or catalog mutation, as in the reset-wait tests.
    const disposable = pg.getenv("PGZX_TEST_DISPOSABLE");
    if (disposable == null or !std.mem.eql(u8, std.mem.span(disposable), "1")) return error.SkipZigTest;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    try setup();
    defer cleanup();
    const oid = try codec.resolve(Mood);
    const array_oid = try codec.resolve(Moods);
    const absent = pg.NullableDatum{ .value = 0, .isnull = true };
    // Deliberately corrupt only these disposable catalog rows. Each mutation
    // must fail at resolution, before NULL can hide an incompatible layout.
    inline for (.{ "typlen=8", "typbyval=false", "typalign='d'", "typisdefined=false" }) |change| {
        _ = try pgzx.spi.exec("UPDATE pg_catalog.pg_type SET " ++ change ++ " WHERE oid='a.mood'::pg_catalog.regtype", .{});
        defer _ = pgzx.spi.exec("UPDATE pg_catalog.pg_type SET typlen=4,typbyval=true,typalign='i',typisdefined=true WHERE oid=" ++
            "(SELECT oid FROM pg_catalog.pg_type WHERE typnamespace='a'::pg_catalog.regnamespace AND typname='mood')", .{}) catch {};
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Mood, absent, oid, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?Mood, null, oid, pg.CurrentMemoryContext));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Moods, absent, array_oid, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?Moods, null, array_oid, pg.CurrentMemoryContext));
    }
    _ = try pgzx.spi.exec("UPDATE pg_catalog.pg_type SET typlen=4 WHERE oid='a.mood[]'::pg_catalog.regtype", .{});
    defer _ = pgzx.spi.exec("UPDATE pg_catalog.pg_type SET typlen=-1 WHERE oid='a.mood[]'::pg_catalog.regtype", .{}) catch {};
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Moods, absent, array_oid, .argument));
    try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?Moods, null, array_oid, pg.CurrentMemoryContext));
}

var entered: i32 = 0;
fn calls() i32 {
    return entered;
}
fn identity(value: ?Mood) ?Mood {
    entered += 1;
    return value;
}
fn arrayIdentity(value: ?Moods) ?Moods {
    entered += 1;
    return value;
}
fn emit(out: *sql.SetOf(?Mood), value: ?Mood) !void {
    entered += 1;
    try out.put(value);
    try out.put(null);
}
fn empty(_: *sql.SetOf(?Mood)) void {
    entered += 1;
}
fn emitRow(out: *sql.SetOf(struct { mood: ?Mood, moods: ?Moods }), value: ?Mood, values: ?Moods) !void {
    entered += 1;
    try out.put(.{ .mood = value, .moods = values });
}
fn step(state: ?Mood, value: ?Mood) ?Mood {
    entered += 1;
    return value orelse state;
}
fn final(state: ?Mood) ?Mood {
    entered += 1;
    return state;
}
fn trigger(t: *sql.Trigger) !sql.TriggerAction {
    const value = try t.new(?Mood, 1);
    try t.setNew(1, if (value) |_| @as(?Mood, .{ .value = .ok }) else null);
    const values = try t.new(?Moods, 2);
    try t.setNew(2, values);
    return .proceed;
}
comptime {
    sql.function("pgzx_named_calls", calls);
    sql.function("pgzx_named_echo", identity);
    sql.function("pgzx_named_array", arrayIdentity);
    sql.setFunction("pgzx_named_set", emit);
    sql.setFunction("pgzx_named_empty", empty);
    sql.setFunction("pgzx_named_row", emitRow);
    sql.aggregate("pgzx_named_step", step, "pgzx_named_final", final);
    sql.trigger("pgzx_named_trigger", trigger);
}
