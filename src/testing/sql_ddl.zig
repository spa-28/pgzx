const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const ddl = sql.ddl;

const Mood = sql.Enum(.{ .extension = "demo", .name = "mood" }, enum { sad, ok });
fn echoMood(value: Mood) Mood {
    return value;
}
const items = .{ ddl.function("echo", "demo_echo", echoMood, .{}), ddl.define(Mood) };

pub fn testDdlReverseDependenciesAndExactScalarSql() !void {
    const script = comptime ddl.render("demo", items);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE").? < std.mem.find(u8, script, "CREATE FUNCTION").?);
    try std.testing.expectEqualStrings(
        "DO LANGUAGE plpgsql 'BEGIN IF EXISTS (SELECT FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace WHERE n.nspname = ''pg_catalog'' AND t.typname IN (''mood'')) THEN RAISE EXCEPTION USING ERRCODE = ''42710'', MESSAGE = ''pgzx.sql.ddl: extension-local type name conflicts with pg_catalog; use an explicit schema identity''; END IF; END';\n" ++
            "CREATE TYPE \"mood\" AS ENUM ('sad', 'ok');\n" ++
            "CREATE FUNCTION \"echo\"(\"mood\") RETURNS \"mood\" AS 'MODULE_PATHNAME', 'demo_echo' LANGUAGE C;\n",
        script,
    );
}

const Odd = sql.Enum(.{ .schema = "a\"b", .name = "odd\"type" }, enum { @"it's\\ok" });
const Inner = sql.Composite(.{ .extension = "demo", .name = "inner" }, struct { mood: ?Mood });
const Outer = sql.Composite(.{ .extension = "demo", .name = "outer" }, struct { @"odd\"field": Inner, values: sql.Array(Mood) });
fn odd(value: Odd) Odd {
    return value;
}
fn integer(value: i32) i32 {
    return value;
}
fn optional(value: ?i32, _: pgzx.pg.FunctionCallInfo) !?i32 {
    return value;
}
fn text(value: []const u8) []const u8 {
    return value;
}
pub fn testDdlQuotingOverloadsAndNestedCompositeOrder() !void {
    const script = comptime ddl.render("demo", .{
        ddl.function("say\"it", "demo_odd", odd, .{}),
        ddl.function("echo", "demo_int", integer, .{ .strict = true }),
        ddl.function("echo", "demo_text", text, .{ .volatility = .immutable, .parallel = .safe }),
        ddl.define(Outer),
        ddl.define(Inner),
        ddl.define(Odd),
        ddl.define(Mood),
    });
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"mood\"").? < std.mem.find(u8, script, "CREATE TYPE \"inner\"").?);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"inner\"").? < std.mem.find(u8, script, "CREATE TYPE \"outer\"").?);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"a\"\"b\".\"odd\"\"type\" AS ENUM (E'it''s\\\\ok');\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"outer\" AS (\"odd\"\"field\" \"inner\", \"values\" \"mood\"[]);\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"echo\"(integer) RETURNS integer AS 'MODULE_PATHNAME', 'demo_int' LANGUAGE C STRICT;\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"echo\"(text) RETURNS text AS 'MODULE_PATHNAME', 'demo_text' LANGUAGE C IMMUTABLE PARALLEL SAFE;\n") != null);
    try std.testing.expectEqualStrings(
        "CREATE FUNCTION \"optional\"(integer) RETURNS integer AS 'MODULE_PATHNAME', 'demo_optional' LANGUAGE C;\n",
        comptime ddl.render("demo", .{ddl.function("optional", "demo_optional", optional, .{})}),
    );
}

const FixedCodec = struct {
    pub const Value = i32;
    pub const storage: sql.StorageLayout = .{ .length = 4, .alignment = .int };
    pub fn parse(_: []const u8) !Value {
        return 7;
    }
    pub fn format(_: Value) ![:0]const u8 {
        return "7";
    }
    pub fn encode(_: Value) ![]const u8 {
        return &.{ 0, 0, 0, 7 };
    }
    pub fn decode(_: []const u8) !Value {
        return 7;
    }
};
const VariableCodec = struct {
    pub const Value = []const u8;
    pub const storage: sql.StorageLayout = .{ .length = null, .alignment = .double };
    pub fn parse(value: []const u8) !Value {
        return value;
    }
    pub fn format(_: Value) ![:0]const u8 {
        return "bytes";
    }
    pub fn encode(value: Value) ![]const u8 {
        return value;
    }
    pub fn decode(value: []const u8) !Value {
        return value;
    }
};
const Token = sql.Custom(.{ .extension = "demo", .name = "token" }, FixedCodec);
const Packet = sql.Custom(.{ .extension = "demo", .name = "packet" }, VariableCodec);

pub fn testDdlAcceptsCompatibleNamedAliases() !void {
    const Aliases = struct {
        const Tag = sql.Enum(Mood.identity, enum(u8) { ok = 9, sad = 5 });
        const Record = sql.Composite(Inner.identity, struct { mood: Tag });
        const Bytes = sql.Custom(Token.identity, struct {
            pub const Value = [4]u8;
            pub const storage = FixedCodec.storage;
        });
        fn convert(_: ?sql.Array(Record), _: Bytes) !?Tag {
            return null;
        }
    };
    const script = comptime ddl.render("demo", .{
        ddl.function("convert", "demo_convert", Aliases.convert, .{}),
        ddl.define(Inner),
        ddl.define(Mood),
        ddl.base(Token, "demo_token_in", "demo_token_out"),
    });
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"convert\"(\"inner\"[], \"token\") RETURNS \"mood\"") != null);
}

fn series(out: *sql.SetOf(i32), n: i32) !void {
    try out.put(n);
}
const Row = struct { number: i32, mood: ?Mood };
fn table(out: *sql.SetOf(Row)) !void {
    try out.put(.{ .number = 1, .mood = null });
}
fn step(state: ?i64, value: ?i32) ?i64 {
    return (state orelse 0) + (value orelse 0);
}
fn final(state: ?i64) ?i64 {
    return state;
}
fn trigger(_: *sql.Trigger) sql.TriggerAction {
    return .proceed;
}
const callbacks = .{
    ddl.base(Token, "demo_token_in", "demo_token_out"),
    ddl.base(Packet, "demo_packet_in", "demo_packet_out"),
    ddl.setFunction("series", "demo_series", series, .{}),
    ddl.setFunction("table", "demo_table", table, .{}),
    ddl.aggregate("sum", "demo_step", step, "demo_final", final, .{ .initial = "0" }),
    ddl.trigger("trigger", "demo_trigger", trigger),
    ddl.define(Mood),
    ddl.function("echo", "demo_echo", echoMood, .{}),
    ddl.function("registered", "demo_registered", optional, .{}),
};
comptime {
    ddl.register(callbacks);
}

pub fn testDdlBaseLayoutsSetAggregateAndTriggerSql() !void {
    const script = comptime ddl.render("demo", callbacks);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"token\";\n").? < std.mem.find(u8, script, "CREATE FUNCTION \"demo_token_in\"").?);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"demo_token_in\"(cstring) RETURNS \"token\" AS 'MODULE_PATHNAME', 'demo_token_in' LANGUAGE C STRICT;\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"token\" (INPUT = '' || ns || ''.\"demo_token_in\", OUTPUT = '' || ns || ''.\"demo_token_out\", INTERNALLENGTH = 4, ALIGNMENT = int4, STORAGE = plain)") != null);
    try std.testing.expect(std.mem.find(u8, script, "INTERNALLENGTH = VARIABLE, ALIGNMENT = double, STORAGE = extended") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"series\"(integer) RETURNS SETOF integer AS 'MODULE_PATHNAME', 'demo_series' LANGUAGE C;\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"table\"() RETURNS TABLE (\"number\" integer, \"mood\" \"mood\")") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"demo_step\"(bigint, integer) RETURNS bigint").? < std.mem.find(u8, script, "CREATE AGGREGATE").?);
    try std.testing.expect(std.mem.find(u8, script, "CREATE AGGREGATE \"sum\"(integer) (SFUNC = '' || ns || ''.\"demo_step\", STYPE = bigint, FINALFUNC = '' || ns || ''.\"demo_final\", INITCOND = ''''0'''')") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"trigger\"() RETURNS trigger AS 'MODULE_PATHNAME', 'demo_trigger' LANGUAGE C;\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE TRIGGER") == null);
}

pub fn testDdlBaseExplicitSchemaQualifiesBothCallbacksStatically() !void {
    const Fixed = sql.Custom(.{ .schema = "a\"b", .name = "token" }, FixedCodec);
    const script = comptime ddl.render("demo", .{ddl.base(Fixed, "int4in", "int4out")});
    try std.testing.expect(std.mem.find(u8, script, "CREATE TYPE \"a\"\"b\".\"token\" (INPUT = \"a\"\"b\".\"int4in\", OUTPUT = \"a\"\"b\".\"int4out\",") != null);
    try std.testing.expect(std.mem.find(u8, script, "DO LANGUAGE") == null);
}

pub fn testDdlForeignReferencesAreQualifiedAndExplicit() !void {
    const Foreign = sql.Enum(.{ .extension = "foreign", .name = "mood" }, enum { sad });
    const Qualified = sql.Enum(.{ .schema = "dep\"schema", .name = "mood" }, enum { sad });
    const Box = sql.Composite(.{ .extension = "demo", .name = "box" }, struct { value: Foreign });
    const F = struct {
        fn echo(value: Foreign) Foreign {
            return value;
        }
        fn unbox(value: sql.Composite(Box.identity, struct { value: Qualified })) Qualified {
            return value.value.value;
        }
    };
    const script = comptime ddl.render("demo", .{ ddl.requires("foreign", "dep\"schema"), ddl.define(Box), ddl.function("unbox", "demo_unbox", F.unbox, .{}) });
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"unbox\"(\"box\") RETURNS \"dep\"\"schema\".\"mood\"") != null);
    try std.testing.expectEqualStrings(
        "CREATE FUNCTION \"foreign_echo\"(\"dep\"\"schema\".\"mood\") RETURNS \"dep\"\"schema\".\"mood\" AS 'MODULE_PATHNAME', 'demo_foreign' LANGUAGE C;\n",
        comptime ddl.render("demo", .{ ddl.requires("foreign", "dep\"schema"), ddl.function("foreign_echo", "demo_foreign", F.echo, .{}) }),
    );
}

// pg_catalog is implicitly searched first in a normal extension installation.
// A guard must reject even unsupported catalog names, not just public codecs.
pub fn testDdlRejectsCatalogCollisionsBeforeCreatingTypes() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA ddl_collision; SET LOCAL search_path=ddl_collision,pg_temp", .{});
    defer _ = pgzx.spi.exec("SET LOCAL search_path=public; DROP SCHEMA ddl_collision CASCADE", .{}) catch {};
    inline for (.{ "text", "uuid", "point", "pg_type", "_int4" }) |name| {
        const Local = sql.Enum(.{ .extension = "demo", .name = name }, enum { ok });
        const LocalRow = sql.Composite(.{ .extension = "demo", .name = "collision_row" }, struct { value: Local, builtin: []const u8 });
        const script = comptime ddl.render("demo", .{ ddl.define(Local), ddl.define(LocalRow) });
        _ = try pgzx.spi.exec("DO $check$ BEGIN " ++ script ++
            " RAISE EXCEPTION 'missing catalog-collision rejection for " ++ name ++ "'; " ++
            "EXCEPTION WHEN duplicate_object THEN " ++
            "IF SQLERRM NOT LIKE 'pgzx.sql.ddl:%pg_catalog%' THEN RAISE; END IF; END $check$", .{});
    }
    var rows = try s.query("SELECT NOT EXISTS (SELECT FROM pg_type t JOIN pg_namespace n ON n.oid=t.typnamespace WHERE n.nspname='ddl_collision'), current_setting('search_path')", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect(try rows.get(bool, 1));
    try std.testing.expectEqualStrings("ddl_collision, pg_temp", try rows.get([]const u8, 2));
}

pub fn testDdlExplicitCatalogNamesKeepBuiltinFieldsUnshadowed() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA ddl_qualified; SET LOCAL search_path=ddl_qualified,pg_temp", .{});
    defer _ = pgzx.spi.exec("SET LOCAL search_path=public; DROP SCHEMA ddl_qualified CASCADE", .{}) catch {};
    const Explicit = sql.Enum(.{ .schema = "ddl_qualified", .name = "text" }, enum { ok });
    const OddLocal = sql.Enum(.{ .extension = "demo", .name = "odd'\\$guard$\"" }, enum { ok });
    const QualifiedRow = sql.Composite(.{ .schema = "ddl_qualified", .name = "qualified_row" }, struct { named: Explicit, odd: OddLocal, builtin_text: []const u8, builtin_uuid: sql.Uuid });
    const script = comptime ddl.render("demo", .{ ddl.define(Explicit), ddl.define(OddLocal), ddl.define(QualifiedRow) });
    _ = try pgzx.spi.exec(script ++ "", .{});
    var rows = try s.query("SELECT pg_typeof((NULL::qualified_row).named)::oid='ddl_qualified.text'::regtype::oid, " ++
        "pg_typeof((NULL::qualified_row).builtin_text)::oid='pg_catalog.text'::regtype::oid, " ++
        "pg_typeof((NULL::qualified_row).builtin_uuid)::oid='pg_catalog.uuid'::regtype::oid, " ++
        "pg_typeof((NULL::qualified_row).odd)::oid=(SELECT oid FROM pg_type WHERE typnamespace='ddl_qualified'::regnamespace AND typname=E'odd''\\\\$guard$\"')", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    inline for (1..5) |column| try std.testing.expect(try rows.get(bool, column));
}

fn strictMismatch(state: i64, value: i32) i64 {
    return state + value;
}
fn strictEmpty(state: i64) i64 {
    return state + 1;
}
fn strictMatch(state: i64, value: i64) i64 {
    return state + value;
}
fn strictFinal(state: ?i64) ?i64 {
    return state;
}
const strict_items = .{
    ddl.aggregate("ddl_initialized", "demo_strict_step", strictMismatch, "demo_strict_final", strictFinal, .{ .initial = "10", .step = .{ .strict = true } }),
    ddl.aggregate("ddl_zero", "demo_zero_step", strictEmpty, "demo_zero_final", strictFinal, .{ .initial = "10", .step = .{ .strict = true } }),
    ddl.aggregate("ddl_matched", "demo_match_step", strictMatch, "demo_match_final", strictFinal, .{ .step = .{ .strict = true } }),
    ddl.aggregate("ddl_%I'\"sum", "demo_text_step", text, "demo_text_final", text, .{ .initial = "it's\\%I", .step = .{ .strict = true } }),
};
comptime {
    ddl.register(strict_items);
}

pub fn testDdlStrictAggregateExplicitAndFirstInputInitialization() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA ddl_aggregate; SET LOCAL search_path=ddl_aggregate,pg_temp", .{});
    defer _ = pgzx.spi.exec("SET LOCAL search_path=public; DROP SCHEMA ddl_aggregate CASCADE", .{}) catch {};
    const generated = comptime ddl.render("demo", strict_items);
    // Execute the renderer's actual bytes, replacing only the extension loader's
    // MODULE_PATHNAME placeholder for this isolated native unit fixture.
    var script = std.ArrayList(u8).empty;
    defer script.deinit(pgzx.mem.PGCurrentContextAllocator);
    var parts = std.mem.splitSequence(u8, generated, "MODULE_PATHNAME");
    try script.appendSlice(pgzx.mem.PGCurrentContextAllocator, parts.next().?);
    while (parts.next()) |part| {
        try script.appendSlice(pgzx.mem.PGCurrentContextAllocator, "$libdir/pgzx_unit");
        try script.appendSlice(pgzx.mem.PGCurrentContextAllocator, part);
    }
    try script.append(pgzx.mem.PGCurrentContextAllocator, 0);
    _ = try pgzx.spi.exec(script.items[0 .. script.items.len - 1 :0], .{});
    var rows = try s.query("SELECT ddl_initialized(x), ddl_zero(*), ddl_matched(x::bigint) FROM (VALUES (3),(NULL),(4)) t(x)", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(17, try rows.get(i64, 1));
    try std.testing.expectEqual(13, try rows.get(i64, 2));
    try std.testing.expectEqual(7, try rows.get(i64, 3));
    var empty = try s.query("SELECT ddl_initialized(x), ddl_zero(*), ddl_matched(x::bigint), \"ddl_%I'\"\"sum\"(*) FROM (SELECT 1 x WHERE false) t", .{});
    defer empty.deinit();
    try std.testing.expect(empty.next());
    try std.testing.expectEqual(10, try empty.get(i64, 1));
    try std.testing.expectEqual(10, try empty.get(i64, 2));
    try std.testing.expectEqual(@as(?i64, null), try empty.get(?i64, 3));
    try std.testing.expectEqualStrings("it's\\%I", try empty.get([]const u8, 4));
}

pub fn testDdlRegistrationDispatchesOriginalCallbacks() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.ddl_registered(integer) RETURNS integer AS '$libdir/pgzx_unit','demo_registered' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.ddl_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit','demo_series' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.ddl_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','demo_step' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.ddl_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','demo_final' LANGUAGE C; " ++
        "CREATE AGGREGATE pg_temp.ddl_sum(integer) (SFUNC=pg_temp.ddl_step,STYPE=bigint,FINALFUNC=pg_temp.ddl_final)", .{});
    var rows = try s.query("SELECT pg_temp.ddl_registered(NULL) IS NULL, pg_temp.ddl_registered(42), (SELECT sum(v) FROM pg_temp.ddl_series(7) v), (SELECT pg_temp.ddl_sum(v) FROM (VALUES (3),(4)) t(v))", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect(try rows.get(bool, 1));
    try std.testing.expectEqual(42, try rows.get(i32, 2));
    try std.testing.expectEqual(7, try rows.get(i64, 3));
    try std.testing.expectEqual(7, try rows.get(i64, 4));
}
