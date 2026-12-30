const std = @import("std");
const pgzx = @import("../pgzx.zig");
const sql = pgzx.sql;
const ddl = sql.ddl;

const Mood = sql.Enum(.{ .extension = "demo", .name = "mood" }, enum { sad, ok });
fn echoMood(value: Mood) Mood {
    return value;
}
const items = .{ ddl.function("echo", "demo_echo", echoMood, .{}), ddl.define(Mood) };

pub fn testDdlEventTriggerMetadataOnlyAndOptInBindings() !void {
    const Poison = struct {
        fn audit(_: *const sql.EventTrigger) !void {
            @compileError("event callback body reached");
        }
    };
    const Audit = ddl.eventTrigger("audit_ddl", "audit_ddl", Poison.audit);
    const function_only = comptime ddl.render("demo", .{Audit});
    try std.testing.expectEqualStrings(
        "CREATE FUNCTION \"audit_ddl\"() RETURNS event_trigger AS 'MODULE_PATHNAME', 'audit_ddl' LANGUAGE C;\n",
        function_only,
    );
    try std.testing.expect(std.mem.find(u8, function_only, "CREATE EVENT TRIGGER") == null);
    const End = ddl.bindEventTrigger("audit_changes", Audit, .{ .event = .ddl_command_end, .tags = &.{ "CREATE TABLE", "ALTER TABLE" } });
    const Drop = ddl.bindEventTrigger("audit_drop", Audit, .{ .event = .sql_drop });
    const script = comptime ddl.render("demo", .{ End, Drop, Audit });
    try std.testing.expect(std.mem.startsWith(u8, script, function_only));
    try std.testing.expect(std.mem.find(u8, script, "CREATE EVENT TRIGGER \"audit_changes\" ON ddl_command_end WHEN TAG IN (''''CREATE TABLE'''', ''''ALTER TABLE'''') EXECUTE FUNCTION '' || ns || ''.\"audit_ddl\"()") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE EVENT TRIGGER \"audit_drop\" ON sql_drop EXECUTE FUNCTION '' || ns || ''.\"audit_ddl\"()") != null);
}

pub fn testDdlEventTriggerNestedSqlQuoting() !void {
    const Poison = struct {
        fn audit(_: *const sql.EventTrigger) void {
            @compileError("event callback body reached");
        }
    };
    const Audit = ddl.eventTrigger("audit'\"\\$body$", "quoted_event", Poison.audit);
    const Binding = ddl.bindEventTrigger("binding'\"\\$body$", Audit, .{ .event = .ddl_command_start, .tags = &.{"TAG '\"\\$body$"} });
    try std.testing.expectEqualStrings(
        \\CREATE FUNCTION "audit'""\$body$"() RETURNS event_trigger AS 'MODULE_PATHNAME', 'quoted_event' LANGUAGE C;
        \\DO LANGUAGE plpgsql E'DECLARE ns pg_catalog.text := pg_catalog.quote_ident(pg_catalog.current_schema()); BEGIN EXECUTE E''CREATE EVENT TRIGGER "binding''''""\\\\$body$" ON ddl_command_start WHEN TAG IN (E''''TAG ''''''''"\\\\\\\\$body$'''') EXECUTE FUNCTION '' || ns || E''."audit''''""\\\\$body$"()''; END';
        \\
    ,
        comptime ddl.render("demo", .{ Binding, Audit }),
    );
}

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

const StreamMetadata = struct {
    const State = struct {
        pub fn next(_: *@This()) !sql.StreamStep(i32) {
            @compileError("DDL analyzed stream next body");
        }
        pub fn deinit(_: *@This()) void {
            @compileError("DDL analyzed stream deinit body");
        }
    };
    fn series(_: pgzx.pg.FunctionCallInfo, _: i32) !State {
        @compileError("DDL analyzed stream factory body");
    }
    const Alias = sql.Enum(Mood.identity, enum(u8) { ok = 9, sad = 5 });
    const TableState = struct {
        pub fn next(_: *@This()) sql.StreamStep(struct { @"odd\"field": ?sql.Array(Alias), number: i32 }) {
            @compileError("DDL analyzed table next body");
        }
    };
    fn table() TableState {
        @compileError("DDL analyzed table factory body");
    }
    const Named = sql.Composite(Inner.identity, struct { mood: Alias });
    const NamedState = struct {
        pub fn next(_: *@This()) sql.StreamStep(?Named) {
            @compileError("DDL analyzed named next body");
        }
    };
    fn named() NamedState {
        @compileError("DDL analyzed named factory body");
    }
};

pub fn testDdlStreamMetadataWithoutAnalyzingBodies() !void {
    const Script = comptime ddl.render("demo", .{ddl.streamFunction("series", "demo_series", StreamMetadata.series, .{ .strict = true })});
    try std.testing.expectEqualStrings(
        "CREATE FUNCTION \"series\"(integer) RETURNS SETOF integer AS 'MODULE_PATHNAME', 'demo_series' LANGUAGE C STRICT;\n",
        Script,
    );
    const script = comptime ddl.render("demo", .{
        ddl.streamFunction("table", "demo_stream_table", StreamMetadata.table, .{ .volatility = .stable, .parallel = .restricted }),
        ddl.streamFunction("named", "demo_stream_named", StreamMetadata.named, .{}),
        ddl.define(Inner),
        ddl.define(Mood),
    });
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"table\"() RETURNS TABLE (\"odd\"\"field\" \"mood\"[], \"number\" integer) AS 'MODULE_PATHNAME', 'demo_stream_table' LANGUAGE C STABLE PARALLEL RESTRICTED;\n") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"named\"() RETURNS SETOF \"inner\" AS 'MODULE_PATHNAME', 'demo_stream_named' LANGUAGE C;\n") != null);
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
const StreamSeries = struct {
    current: i32 = 0,
    limit: i32,
    pub fn next(self: *@This()) sql.StreamStep(i32) {
        if (self.current >= self.limit) return .done;
        defer self.current += 1;
        return .{ .row = self.current };
    }
};
fn streamSeries(n: i32) StreamSeries {
    return .{ .limit = n };
}
const callbacks = .{
    ddl.streamFunction("stream_series", "demo_stream_series", streamSeries, .{ .strict = true }),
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

pub fn testDdlEventBindingsFollowAggregatesAndHaveTheirOwnNamespace() !void {
    const Poison = struct {
        fn audit(_: *const sql.EventTrigger) error{Failed}!void {
            @compileError("event callback body reached");
        }
        fn plain() void {
            @compileError("ordinary callback body reached");
        }
    };
    const Audit = ddl.eventTrigger("audit_ddl", "audit_ddl", Poison.audit);
    // Binding names share neither the function namespace nor native symbols.
    const Binding = ddl.bindEventTrigger("audit_ddl", Audit, .{ .event = .table_rewrite });
    const declarations = .{Binding} ++ callbacks ++ .{ Audit, ddl.function("audit_ddl", "audit_scalar", integer, .{}), ddl.function("audit_drop", "drop_scalar", Poison.plain, .{}) };
    const script = comptime ddl.render("demo", declarations);
    try std.testing.expect(std.mem.find(u8, script, "CREATE AGGREGATE").? < std.mem.find(u8, script, "CREATE EVENT TRIGGER").?);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"audit_ddl\"(integer) RETURNS integer") != null);
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"audit_drop\"() RETURNS void") != null);
    try std.testing.expect(std.mem.find(u8, script, "ON table_rewrite EXECUTE FUNCTION '' || ns || ''.\"audit_ddl\"()") != null);
    try std.testing.expect(std.mem.find(u8, script, "WHEN TAG") == null);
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

const ParallelMetadata = struct {
    fn combine(_: ?i64, _: ?i64) ?i64 {
        @compileError("DDL analyzed combine body");
    }
    const parts = .{
        .step = .{ .symbol = "parallel_step", .func = step },
        .combine = .{ .symbol = "parallel_combine", .func = combine },
        .final = .{ .symbol = "parallel_final", .func = final },
    };
    // T deliberately resembles a SQL wrapper; it is NOT a SQL dependency.
    const T = sql.Enum(.{ .extension = "missing", .name = "private" }, enum { ok });
    fn managedStep(_: *sql.AggregateState(T), _: ?i32) void {
        @compileError("DDL analyzed managed step body");
    }
    fn managedCombine(_: *sql.AggregateState(T), _: ?*const T) void {
        @compileError("DDL analyzed managed combine body");
    }
    fn managedFinal(_: ?*const T) ?i64 {
        @compileError("DDL analyzed managed final body");
    }
    fn serial(_: *const T) []const u8 {
        @compileError("DDL analyzed serial body");
    }
    fn deserial(_: []const u8) T {
        @compileError("DDL analyzed deserial body");
    }
    const managed = .{
        .step = .{ .symbol = "managed_step", .func = managedStep },
        .combine = .{ .symbol = "managed_combine", .func = managedCombine },
        .final = .{ .symbol = "managed_final", .func = managedFinal },
        .serial = .{ .symbol = "managed_serial", .func = serial },
        .deserial = .{ .symbol = "managed_deserial", .func = deserial },
    };
};

pub fn testDdlParallelRolesPoliciesAndPrivateInternalMetadata() !void {
    const script = comptime ddl.render("demo", .{ddl.parallelAggregate("my_sum", ParallelMetadata.parts, .{ .parallel = .safe })});
    try std.testing.expect(std.mem.find(u8, script, "COMBINEFUNC = '' || ns || ''.\"parallel_combine\", PARALLEL = SAFE)") != null);
    try std.testing.expect(std.mem.find(u8, script, "SERIALFUNC") == null);
    const unsafe = comptime ddl.render("demo", .{ddl.parallelAggregate("my_sum", ParallelMetadata.parts, .{ .step = .{ .parallel = .safe }, .combine = .{ .parallel = .safe }, .final = .{ .parallel = .safe } })});
    try std.testing.expect(std.mem.find(u8, unsafe, "PARALLEL = UNSAFE") != null);
    const managed = comptime ddl.render("demo", .{ddl.parallelAggregate("managed", ParallelMetadata.managed, .{ .parallel = .safe })});
    inline for (.{
        "CREATE FUNCTION \"managed_step\"(internal, integer) RETURNS internal AS 'MODULE_PATHNAME', 'managed_step' LANGUAGE C;\n",
        "CREATE FUNCTION \"managed_combine\"(internal, internal) RETURNS internal AS 'MODULE_PATHNAME', 'managed_combine' LANGUAGE C;\n",
        "CREATE FUNCTION \"managed_final\"(internal) RETURNS bigint AS 'MODULE_PATHNAME', 'managed_final' LANGUAGE C;\n",
        "CREATE FUNCTION \"managed_serial\"(internal) RETURNS bytea AS 'MODULE_PATHNAME', 'managed_serial' LANGUAGE C STRICT;\n",
        "CREATE FUNCTION \"managed_deserial\"(bytea, internal) RETURNS internal AS 'MODULE_PATHNAME', 'managed_deserial' LANGUAGE C STRICT;\n",
        "SERIALFUNC = '' || ns || ''.\"managed_serial\", DESERIALFUNC = '' || ns || ''.\"managed_deserial\", PARALLEL = SAFE)",
    }) |fragment| try std.testing.expect(std.mem.find(u8, managed, fragment) != null);
    try std.testing.expect(std.mem.find(u8, managed, "INITCOND") == null);
}

const MovingMetadata = struct {
    fn add(_: i32, _: i32) i32 {
        @compileError("DDL analyzed moving forward body");
    }
    fn result(_: ?i32) ?i32 {
        @compileError("DDL analyzed moving final body");
    }
    fn leave(_: i32, _: i32) sql.Inverse(i32) {
        @compileError("DDL analyzed moving inverse body");
    }
    const parts = .{
        .plain = .{ .step = .{ .symbol = "ddl_win_add", .func = add }, .final = .{ .symbol = "ddl_win_result", .func = result } },
        .moving = .{ .step = .{ .symbol = "ddl_win_enter", .func = add }, .inverse = .{ .symbol = "ddl_win_leave", .func = leave } },
    };
    const strict = ddl.MovingAggregateOptions{
        .plain = .{ .step = .{ .strict = true } },
        .moving = .{ .step = .{ .strict = true }, .inverse = .{ .strict = true } },
    };
};

pub fn testDdlMovingStrictDefaultsWithoutFinalOrBodyAnalysis() !void {
    // Bare metadata is also an eager consumer, without native exports or render.
    comptime {
        _ = ddl.movingAggregate("bare", MovingMetadata.parts, MovingMetadata.strict);
    }
    const script = comptime ddl.render("demo", .{ddl.movingAggregate("window_sum", MovingMetadata.parts, MovingMetadata.strict)});
    inline for (.{ "MSFUNC = ", "MINVFUNC = ", "MSTYPE = integer", "PARALLEL = UNSAFE" }) |fragment|
        try std.testing.expect(std.mem.find(u8, script, fragment) != null);
    try std.testing.expect(std.mem.find(u8, script, "MFINALFUNC") == null);
}

const MovingManagedMetadata = struct {
    fn leave(_: *sql.AggregateState(ParallelMetadata.T), _: ?i32) sql.Inverse(void) {
        @compileError("DDL analyzed managed inverse body");
    }
    const branch = .{
        .step = .{ .symbol = "moving_managed_step", .func = ParallelMetadata.managedStep },
        .inverse = .{ .symbol = "moving_managed_inverse", .func = leave },
        .final = .{ .symbol = "moving_managed_final", .func = ParallelMetadata.managedFinal },
    };
    fn enter(_: ?i64, _: ?i32) i64 {
        @compileError("DDL analyzed SQL moving body");
    }
    fn inverse(_: i64, _: ?i32) sql.Inverse(i64) {
        @compileError("DDL analyzed SQL inverse body");
    }
    const sql_branch = .{
        .step = .{ .symbol = "moving_sql_step", .func = enter },
        .inverse = .{ .symbol = "moving_sql_inverse", .func = inverse },
    };
};

pub fn testDdlMovingMixedStatesAllRolesAndIndependentPolicies() !void {
    inline for (.{ ParallelMetadata.parts, ParallelMetadata.managed, .{ .step = ParallelMetadata.managed.step, .final = ParallelMetadata.managed.final } }) |plain| {
        inline for (.{ MovingManagedMetadata.branch, MovingManagedMetadata.sql_branch }) |moving_branch| {
            const script = comptime ddl.render("demo", .{ddl.movingAggregate("mixed", .{ .plain = plain, .moving = moving_branch }, .{ .parallel = .restricted })});
            try std.testing.expect(std.mem.find(u8, script, "PARALLEL = RESTRICTED") != null);
            try std.testing.expect(std.mem.find(u8, script, "MINVFUNC = ") != null);
            if (@hasField(@TypeOf(plain), "serial")) {
                try std.testing.expect(std.mem.find(u8, script, "SERIALFUNC = ").? < std.mem.find(u8, script, "MSFUNC = ").?);
                try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"managed_deserial\"(bytea, internal) RETURNS internal") != null);
            }
            if (@hasField(@TypeOf(moving_branch), "final")) {
                try std.testing.expect(std.mem.find(u8, script, "MSTYPE = internal, MFINALFUNC = ") != null);
                try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"moving_managed_inverse\"(internal, integer) RETURNS internal") != null);
            } else try std.testing.expect(std.mem.find(u8, script, "MSTYPE = bigint") != null);
        }
    }
    const quoted = comptime ddl.render("demo", .{ddl.movingAggregate("win'\"sum", MovingMetadata.parts, .{
        .plain = .{ .initial = "1'\\", .step = .{ .strict = true, .volatility = .immutable } },
        .moving = .{ .initial = "2'\\", .step = .{ .strict = true }, .inverse = .{ .strict = true } },
    })});
    try std.testing.expect(std.mem.find(u8, quoted, "CREATE AGGREGATE \"win''''\"\"sum\"") != null);
    // INITCOND and MINITCOND pass through both SQL literal quoting layers.
    try std.testing.expect(std.mem.find(u8, quoted, "INITCOND = E''''1") != null);
    try std.testing.expect(std.mem.find(u8, quoted, "MINITCOND = E''''2") != null);
    try std.testing.expect(std.mem.find(u8, quoted, "LANGUAGE C STRICT IMMUTABLE") != null);
    try std.testing.expect(std.mem.find(u8, quoted, "READ_WRITE") == null);
}

pub fn testDdlMovingNamedDependenciesAndInverseAbi() !void {
    const F = struct {
        const Foreign = sql.Enum(.{ .extension = "foreign", .name = "mood" }, enum { ok });
        fn step(_: ?Foreign, _: Foreign) Foreign {
            @compileError("DDL analyzed named step");
        }
        fn final(_: ?Foreign) ?Foreign {
            @compileError("DDL analyzed named final");
        }
        fn inverse(_: Foreign, _: Foreign) sql.Inverse(Foreign) {
            @compileError("DDL analyzed named inverse");
        }
    };
    const script = comptime ddl.render("demo", .{ ddl.requires("foreign", "dep\"schema"), ddl.movingAggregate("named", .{
        .plain = .{ .step = .{ .symbol = "named_s", .func = F.step }, .final = .{ .symbol = "named_f", .func = F.final } },
        .moving = .{ .step = .{ .symbol = "named_ms", .func = F.step }, .inverse = .{ .symbol = "named_mi", .func = F.inverse } },
    }, .{}) });
    try std.testing.expect(std.mem.find(u8, script, "CREATE FUNCTION \"named_mi\"(\"dep\"\"schema\".\"mood\", \"dep\"\"schema\".\"mood\") RETURNS \"dep\"\"schema\".\"mood\"") != null);
    try std.testing.expect(std.mem.find(u8, script, "Inverse") == null);
}

pub fn testDdlRegistrationDispatchesOriginalCallbacks() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE FUNCTION pg_temp.ddl_registered(integer) RETURNS integer AS '$libdir/pgzx_unit','demo_registered' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.ddl_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit','demo_series' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.ddl_stream_series(integer) RETURNS SETOF integer AS '$libdir/pgzx_unit','demo_stream_series' LANGUAGE C STRICT; " ++
        "CREATE FUNCTION pg_temp.ddl_step(bigint,integer) RETURNS bigint AS '$libdir/pgzx_unit','demo_step' LANGUAGE C; " ++
        "CREATE FUNCTION pg_temp.ddl_final(bigint) RETURNS bigint AS '$libdir/pgzx_unit','demo_final' LANGUAGE C; " ++
        "CREATE AGGREGATE pg_temp.ddl_sum(integer) (SFUNC=pg_temp.ddl_step,STYPE=bigint,FINALFUNC=pg_temp.ddl_final)", .{});
    var rows = try s.query("SELECT pg_temp.ddl_registered(NULL) IS NULL, pg_temp.ddl_registered(42), (SELECT sum(v) FROM pg_temp.ddl_series(7) v), (SELECT pg_temp.ddl_sum(v) FROM (VALUES (3),(4)) t(v)), (SELECT array_agg(v) FROM pg_temp.ddl_stream_series(4) v)", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expect(try rows.get(bool, 1));
    try std.testing.expectEqual(42, try rows.get(i32, 2));
    try std.testing.expectEqual(7, try rows.get(i64, 3));
    try std.testing.expectEqual(7, try rows.get(i64, 4));
    const values = try rows.get(sql.Array(i32), 5);
    try std.testing.expectEqualSlices(?i32, &.{ 0, 1, 2, 3 }, values.elements);
}
