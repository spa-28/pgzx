const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");
const varlena = @import("../pgzx/sql/varlena.zig");
const varatt = @import("../pgzx/varatt.zig");
const mem = pgzx.mem;

// Only a native exception boundary may recover a captured PostgreSQL ERROR.
const Caught = struct {
    const Uuid = sql.Custom(.{ .schema = "pg_catalog", .name = "uuid" }, @This());
    pub const Value = [16]u8;
    pub const storage: sql.StorageLayout = .{ .length = 16, .alignment = .char };

    pub fn decode(_: []const u8) !Value {
        _ = sql.Numeric.parse("bad decode") catch return @splat(0);
        return error.ExpectedFailure;
    }
    pub fn encode(_: Value) ![]const u8 {
        _ = sql.Numeric.parse("bad encode") catch return error.UnexpectedNullValue;
        return error.ExpectedFailure;
    }
    fn input(_: Uuid) bool {
        return true;
    }
    fn output() Uuid {
        return .{ .value = @splat(0) };
    }
    fn scalar() i32 {
        _ = sql.Numeric.parse("bad scalar") catch return 42;
        return 0;
    }
    fn materialized(sink: *sql.SetOf(i32)) !void {
        try sink.put(1);
        _ = sql.Numeric.parse("bad set") catch return;
    }
    fn report(cause: bool) !void {
        if (cause) return pgzx.elog.ErrorWithCause(@src(), error.Example, "caught cause", .{});
        return pgzx.elog.Error(@src(), "caught report", .{});
    }
    fn caughtReport(cause: bool) i32 {
        report(cause) catch return 42;
        return 0;
    }
    fn rolledBack() !i32 {
        const owner = pg.CurrentResourceOwner;
        const parent = pg.CurrentMemoryContext;
        try pgzx.err.wrap(pg.BeginInternalSubTransaction, .{null});
        defer pg.CurrentResourceOwner = owner;
        pgzx.elog.ereportNoJump(@src(), .Error, .{pgzx.elog.errmsg("handled report", .{})}) catch {
            _ = pg.MemoryContextSwitchTo(parent);
            const data = pg.CopyErrorData();
            pg.FlushErrorState();
            try pgzx.err.wrap(pg.RollbackAndReleaseCurrentSubTransaction, .{});
            defer pg.FreeErrorData(data);
            try std.testing.expectEqualStrings("handled report", std.mem.span(data.*.message));
            return 42;
        };
        try pgzx.err.wrap(pg.RollbackAndReleaseCurrentSubTransaction, .{});
        return error.ExpectedFailure;
    }
    fn staleFrame() !void {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try rolledBack();
        var rows = try s.query("SELECT 1", .{});
        defer rows.deinit();
    }
    fn recovered() !i32 {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("DO $$ BEGIN PERFORM pg_temp.caught_scalar(); EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END $$", .{});
        var rows = try s.queryTyped(i32, "SELECT 42", .{});
        defer rows.deinit();
        return (try rows.next()) orelse error.MissingRow;
    }
};

comptime {
    sql.function("pgzx_caught_input", Caught.input);
    sql.function("pgzx_caught_output", Caught.output);
    sql.function("pgzx_caught_scalar", Caught.scalar);
    sql.setFunction("pgzx_caught_set", Caught.materialized);
    sql.function("pgzx_caught_recovery", Caught.recovered);
    sql.function("pgzx_caught_report", Caught.caughtReport);
}

pub fn testCaughtReportAndExplicitRollback() !void {
    // Test the error-returning boundary directly: a stale PGErrorStack here
    // must not reach PG_RE_THROW after the native handler consumed the report.
    const function = @import("../pgzx/sql/function.zig");
    const result = function.callChecked(i32, Caught.rolledBack, .{}) catch |e| {
        if (e == error.PGErrorStack) return error.StaleErrorAfterRollback;
        return e;
    };
    try std.testing.expectEqual(42, result);
    // The old SPI frame must still refuse work, without rethrowing an empty stack.
    try std.testing.expectError(error.SqlErrorAlreadyHandled, function.callChecked(void, Caught.staleFrame, .{}));
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.caught_report(boolean) RETURNS integer AS '$libdir/pgzx_unit','pgzx_caught_report' LANGUAGE C;
        \\DO $$ DECLARE cause boolean; BEGIN
        \\  FOREACH cause IN ARRAY ARRAY[false,true] LOOP
        \\    BEGIN
        \\      PERFORM pg_temp.caught_report(cause);
        \\      RAISE EXCEPTION 'report swallowed';
        \\    EXCEPTION WHEN SQLSTATE 'XX000' THEN
        \\      IF SQLERRM IS DISTINCT FROM (CASE WHEN cause THEN 'caught cause: Example' ELSE 'caught report' END) THEN RAISE; END IF;
        \\    END;
        \\  END LOOP;
        \\END $$;
    , .{});
}

pub fn testCaughtCallbackErrorsAndNativeRecovery() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec(
        \\CREATE FUNCTION pg_temp.caught_input(uuid) RETURNS boolean AS '$libdir/pgzx_unit','pgzx_caught_input' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.caught_output() RETURNS uuid AS '$libdir/pgzx_unit','pgzx_caught_output' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.caught_scalar() RETURNS integer AS '$libdir/pgzx_unit','pgzx_caught_scalar' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.caught_set() RETURNS SETOF integer AS '$libdir/pgzx_unit','pgzx_caught_set' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.caught_recovery() RETURNS integer AS '$libdir/pgzx_unit','pgzx_caught_recovery' LANGUAGE C;
    , .{});
    inline for (.{ "caught_input('00000000-0000-0000-0000-000000000000')", "caught_output()", "caught_scalar()", "caught_set()" }) |call| {
        _ = try pgzx.spi.exec("DO $$ BEGIN PERFORM * FROM pg_temp." ++ call ++
            "; RAISE EXCEPTION 'lost backend error'; EXCEPTION WHEN SQLSTATE '22P02' THEN NULL; END $$", .{});
    }
    var rows = try s.queryTyped(i32, "SELECT pg_temp.caught_recovery()", .{});
    defer rows.deinit();
    try std.testing.expectEqual(42, (try rows.next()) orelse return error.MissingRow);
}

pub fn testScalarDescriptions() !void {
    inline for (.{
        .{ bool, "boolean", pg.BOOLOID, sql.Kind.primitive },
        .{ i16, "smallint", pg.INT2OID, sql.Kind.primitive },
        .{ i32, "integer", pg.INT4OID, sql.Kind.primitive },
        .{ i64, "bigint", pg.INT8OID, sql.Kind.primitive },
        .{ f32, "real", pg.FLOAT4OID, sql.Kind.primitive },
        .{ f64, "double precision", pg.FLOAT8OID, sql.Kind.primitive },
        .{ []const u8, "text", pg.TEXTOID, sql.Kind.text },
        .{ sql.Bytea, "bytea", pg.BYTEAOID, sql.Kind.bytea },
        .{ sql.Uuid, "uuid", pg.UUIDOID, sql.Kind.uuid },
        .{ sql.Oid, "oid", pg.OIDOID, sql.Kind.oid },
        .{ sql.Char, "\"char\"", pg.CHAROID, sql.Kind.char },
        .{ sql.Name, "name", pg.NAMEOID, sql.Kind.name },
        .{ sql.CString, "cstring", pg.CSTRINGOID, sql.Kind.cstring },
    }) |e| {
        const d = sql.describe(e[0]).?;
        try std.testing.expectEqualStrings(e[1], d.name);
        try std.testing.expectEqual(@as(pg.Oid, e[2]), d.oid);
        try std.testing.expect(!d.nullable);
        try std.testing.expectEqual(e[3], d.kind);
        try std.testing.expect(sql.describe(?e[0]).?.nullable);
        try std.testing.expectEqual(d.oid, sql.describe(?e[0]).?.oid);
    }
    const void_result = sql.describe(void).?;
    try std.testing.expectEqualStrings("void", void_result.name);
    try std.testing.expectEqual(@as(pg.Oid, pg.VOIDOID), void_result.oid);
    try std.testing.expect(!void_result.nullable);
    try std.testing.expectEqual(sql.Kind.void_result, void_result.kind);
    try std.testing.expect(sql.describe(?void) == null);
    inline for (.{ u8, u16, u32, u64, usize, isize, pg.Datum, [:0]const u8, []u8, ??i32, struct { n: i32 } }) |T|
        try std.testing.expect(sql.describe(T) == null);
}

pub fn testTypedColumns() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT 7::oid, NULL::text, ''::text, 9::int4", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectError(error.SqlTypeMismatch, rows.get(i32, 1));
    try std.testing.expectError(error.SqlTypeMismatch, rows.get(?i32, 2));
    try std.testing.expectError(error.UnexpectedNullValue, rows.get([]const u8, 2));
    const Row = struct { id: sql.Oid, absent: ?[]const u8, empty: []const u8, n: i32 };
    var record: Row = undefined;
    try rows.scan(.{&record});
    try std.testing.expectEqual(7, record.id.value);
    try std.testing.expect(record.absent == null);
    try std.testing.expectEqual(0, record.empty.len);
    try std.testing.expectEqual(9, record.n);
    var nulls = try s.queryTyped(?i32, "SELECT NULL::int4", .{});
    defer nulls.deinit();
    const present = try nulls.next();
    try std.testing.expect(present != null and present.? == null);
    try std.testing.expect((try nulls.next()) == null);
    var names = try s.query("SELECT 'x'::name, 'X'::\"char\"", .{});
    defer names.deinit();
    try std.testing.expect(names.next());
    try std.testing.expectEqualStrings("x", (try names.get(sql.Name, 1)).value);
    try std.testing.expectEqual(@as(u8, 'X'), (try names.get(sql.Char, 2)).value);
    const Named = struct { name: sql.Name, char: ?sql.Char };
    var named: Named = undefined;
    try names.scan(.{&named});
    try std.testing.expectEqualStrings("x", named.name.value);
    try std.testing.expectEqual(@as(u8, 'X'), named.char.?.value);
    var ids = try s.queryTyped(sql.Oid, "SELECT 7::oid", .{});
    defer ids.deinit();
    try std.testing.expectEqual(7, (try ids.next()).?.value);
    try std.testing.expect((try ids.next()) == null);
    var optional_ids = try s.queryTyped(?sql.Oid, "VALUES (NULL::oid), (0::oid)", .{});
    defer optional_ids.deinit();
    const absent_id = try optional_ids.next();
    try std.testing.expect(absent_id != null and absent_id.? == null);
    try std.testing.expectEqual(0, (try optional_ids.next()).?.?.value);
    try std.testing.expect((try optional_ids.next()) == null);
}

pub fn testBorrowedColumns() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT 7::oid, NULL::text, ''::text, 9::int4, 'x'::name, 'X'::\"char\", nameout('sentinel'::name)", .{});
    defer rows.deinit();
    try std.testing.expectError(error.SPIInvalidRowIndex, rows.getBorrowed(i32, 4));
    try std.testing.expect(rows.next());
    try std.testing.expectError(error.SPINoAttribute, rows.getBorrowed(i32, 0));
    try std.testing.expectError(error.SPINoAttribute, rows.getBorrowed(i32, 8));
    try std.testing.expectError(error.SqlTypeMismatch, rows.getBorrowed(i32, 1));
    try std.testing.expectError(error.SqlTypeMismatch, rows.getBorrowed(?i32, 2));
    try std.testing.expectError(error.UnexpectedNullValue, rows.getBorrowed([]const u8, 2));
    try std.testing.expect((try rows.getBorrowed(?[]const u8, 2)) == null);
    try std.testing.expectEqual(7, (try rows.getBorrowed(sql.Oid, 1)).value);
    try std.testing.expectEqualStrings("", try rows.getBorrowed([]const u8, 3));
    try std.testing.expectEqual(9, try rows.getBorrowed(i32, 4));
    const name = try rows.getBorrowed(sql.Name, 5);
    const cstring = try rows.getBorrowed(sql.CString, 7);
    try std.testing.expectEqualStrings("x", name.value);
    try std.testing.expectEqual(@as(u8, 'X'), (try rows.getBorrowed(sql.Char, 6)).value);
    try std.testing.expectEqualStrings("sentinel", cstring.value);
    try std.testing.expectEqual(@as(u8, 0), cstring.value[cstring.value.len]);
    try std.testing.expectEqual(s.work, pg.CurrentMemoryContext);
    try std.testing.expect(!rows.next());
    try std.testing.expectError(error.SPIInvalidRowIndex, rows.getBorrowed(i32, 4));
    rows.deinit();
    try std.testing.expectError(error.SPIInvalidRowIndex, rows.getBorrowed(i32, 4));
}

pub fn testStoredTextAndCString() !void {
    const destination = pg.CurrentMemoryContext;
    const Record = struct { text: []const u8, cstring: sql.CString, name: ?sql.Name };
    var record: Record = undefined;
    var text: []const u8 = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_sql_toast (value text) ON COMMIT DROP", .{});
        _ = try pgzx.spi.exec("ALTER TABLE pgzx_sql_toast ALTER COLUMN value SET STORAGE EXTERNAL", .{});
        _ = try pgzx.spi.exec("INSERT INTO pgzx_sql_toast VALUES (repeat('z', 10000))", .{});
        var rows = try s.query("SELECT value, nameout('sentinel'::name), NULL::name FROM pgzx_sql_toast", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        text = try rows.get([]const u8, 1);
        try rows.scan(.{&record});
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(text.ptr)));
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(record.text.ptr)));
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(record.cstring.value.ptr)));
    }
    try std.testing.expectEqual(10000, text.len);
    try std.testing.expectEqualStrings(text, record.text);
    for (text) |byte| try std.testing.expectEqual(@as(u8, 'z'), byte);
    try std.testing.expectEqualStrings("sentinel", record.cstring.value);
    try std.testing.expectEqual(@as(u8, 0), record.cstring.value[record.cstring.value.len]);
    try std.testing.expect(record.name == null);
}

pub fn testScalarDecodeIdentity() !void {
    const zero = pg.NullableDatum{ .value = 0, .isnull = false };
    const absent = pg.NullableDatum{ .value = 0, .isnull = true };
    try std.testing.expect(!try codec.accepts(i32, pg.InvalidOid));
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?i32, absent, pg.InvalidOid, .argument));
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?i32, absent, pg.TEXTOID, .argument));
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode([]const u8, .{ .value = 1, .isnull = false }, pg.INT4OID, .argument));
    inline for (.{ []const u8, sql.Bytea, sql.Name, sql.CString }) |T|
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(T, zero, sql.describe(T).?.oid, .argument));
    inline for (.{ i16, i32, i64, f32, f64 }) |T|
        try std.testing.expectEqual(@as(T, 0), try codec.decode(T, zero, sql.describe(T).?.oid, .argument));
    try std.testing.expect(!try codec.decode(bool, zero, pg.BOOLOID, .argument));
    try std.testing.expectEqual(0, (try codec.decode(sql.Oid, zero, pg.OIDOID, .argument)).value);
    try std.testing.expectEqual(0, (try codec.decode(sql.Char, zero, pg.CHAROID, .argument)).value);
}

pub fn testColumnDomains() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE DOMAIN pg_temp.pgzx_sql_int AS int4", .{});
    var types = try s.query("SELECT 'pg_temp.pgzx_sql_int'::regtype::oid", .{});
    defer types.deinit();
    try std.testing.expect(types.next());
    const oid = (try types.get(sql.Oid, 1)).value;
    try std.testing.expect(try codec.accepts(i32, oid));
    try std.testing.expect(try codec.accepts(?i32, oid));
    try std.testing.expect(!try codec.accepts(sql.Oid, oid));
    var rows = try s.query("SELECT 9::pg_temp.pgzx_sql_int, NULL::pg_temp.pgzx_sql_int", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    try std.testing.expectEqual(9, try rows.get(i32, 1));
    try std.testing.expect((try rows.get(?i32, 2)) == null);
    try std.testing.expectError(error.SqlTypeMismatch, rows.get(sql.Oid, 1));
    try std.testing.expectError(error.SqlTypeMismatch, rows.get(?sql.Oid, 2));
    try std.testing.expectEqual(9, try rows.getBorrowed(i32, 1));
    try std.testing.expect((try rows.getBorrowed(?i32, 2)) == null);
    try std.testing.expectError(error.SqlTypeMismatch, rows.getBorrowed(sql.Oid, 1));
    try std.testing.expectError(error.SqlTypeMismatch, rows.getBorrowed(?sql.Oid, 2));
    _ = try pgzx.spi.exec("DROP DOMAIN pg_temp.pgzx_sql_int", .{});
}

pub fn testPackedTextAndWrapperCopies() !void {
    const destination = pg.CurrentMemoryContext;
    var text: []const u8 = undefined;
    var name: sql.Name = undefined;
    var cstring: sql.CString = undefined;
    {
        var source = try pgzx.mem.createTempAllocSet("sql packed source", .{ .parent = destination });
        defer source.deinit();
        // A short header can start at any byte, not just a four-byte boundary.
        var short: [5]u8 align(4) = undefined;
        varatt.SET_VARSIZE_1B(&short[1], 4);
        @memcpy(short[2..5], "zig");
        const d: pg.Datum = @intFromPtr(&short[1]);
        const flat = try varlena.detoastPacked(d);
        try std.testing.expectEqual(d, @intFromPtr(flat));
        try std.testing.expectEqualStrings("zig", varlena.payload(flat));
        const nd = pg.NullableDatum{ .value = d, .isnull = false };
        const argument = try codec.decode([]const u8, nd, pg.TEXTOID, .argument);
        try std.testing.expectEqual(@intFromPtr(&short[2]), @intFromPtr(argument.ptr));
        text = try codec.decode([]const u8, nd, pg.TEXTOID, .{ .copy = destination });
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(text.ptr)));
        const name_datum = try pgzx.datum.sliceToDatumName("bounded");
        const name_nd = pg.NullableDatum{ .value = name_datum, .isnull = false };
        const name_argument = try codec.decode(sql.Name, name_nd, pg.NAMEOID, .argument);
        try std.testing.expectEqual(name_datum, @intFromPtr(name_argument.value.ptr));
        name = try codec.decode(sql.Name, name_nd, pg.NAMEOID, .{ .copy = destination });
        const cstring_datum = try pgzx.datum.sliceToDatumCString("sentinel");
        const cstring_nd = pg.NullableDatum{ .value = cstring_datum, .isnull = false };
        const cstring_argument = try codec.decode(sql.CString, cstring_nd, pg.CSTRINGOID, .argument);
        try std.testing.expectEqual(cstring_datum, @intFromPtr(cstring_argument.value.ptr));
        cstring = try codec.decode(sql.CString, cstring_nd, pg.CSTRINGOID, .{ .copy = destination });
        try std.testing.expectEqual(source.context(), pg.CurrentMemoryContext);
    }
    try std.testing.expectEqualStrings("zig", text);
    try std.testing.expectEqualStrings("bounded", name.value);
    try std.testing.expectEqualStrings("sentinel", cstring.value);
    try std.testing.expectEqual(@as(u8, 0), cstring.value[cstring.value.len]);
}

fn echoText(_: pg.FunctionCallInfo, x: ?[]const u8) ?[]const u8 {
    return x;
}
fn badText() []const u8 {
    return "x\x00y";
}
fn badEncoding() []const u8 {
    return "\xff";
}
fn requiredText(x: []const u8) ?[]const u8 {
    return x;
}
comptime {
    sql.function("pgzx_echo_text", echoText);
    sql.function("pgzx_bad_text", badText);
    sql.function("pgzx_bad_encoding", badEncoding);
    sql.function("pgzx_required_text", requiredText);
}
pub fn testSqlSignature() !void {
    const S = sql.signature(echoText);
    try std.testing.expectEqual(1, S.inputs.len);
    try std.testing.expect(S.allows_null_input and S.result.nullable);
    try std.testing.expect(!sql.signature(requiredText).allows_null_input);
}

fn typedIdentity(x: ?i32, _: pg.FunctionCallInfo) !?i32 {
    return x;
}
fn typedVoid() void {}
fn typedError(kind: i32) !void {
    cleaned = false;
    defer cleaned = true;
    return switch (kind) {
        0 => error.SqlTypeMismatch,
        1 => error.UnexpectedNullValue,
        2 => error.InvalidSqlText,
        3 => error.SqlValueTooLarge,
        4 => error.OutOfMemory,
        else => error.TypedCallbackFailure,
    };
}
comptime {
    sql.function("pgzx_typed_identity", typedIdentity);
    sql.function("pgzx_typed_void", typedVoid);
    sql.function("pgzx_typed_error", typedError);
    sql.function("pgzx_typed_raise", raiseViaSpi);
}

pub fn testSqlErrorUnionSignature() !void {
    const S = sql.signature(typedIdentity);
    try std.testing.expectEqual(1, S.inputs.len);
    try std.testing.expect(S.inputs[0].nullable and S.result.nullable and S.allows_null_input);
    try std.testing.expectEqual(@as(pg.Oid, pg.INT4OID), S.result.oid);
    try std.testing.expectEqual(sql.Kind.void_result, sql.signature(typedVoid).result.kind);
    try std.testing.expectEqual(sql.Kind.void_result, sql.signature(typedError).result.kind);
}

pub fn testSqlEncodeScalars() !void {
    const destination = pg.CurrentMemoryContext;
    inline for (.{ true, @as(i16, -12), @as(i32, 34), @as(i64, -56), @as(f32, 1.25), @as(f64, -2.5), sql.Oid{ .value = 7 }, sql.Char{ .value = 255 } }) |value| {
        const T = @TypeOf(value);
        const oid = sql.describe(T).?.oid;
        const nd = try codec.encode(T, value, oid, destination);
        try std.testing.expect(!nd.isnull);
        try std.testing.expectEqualDeep(value, try codec.decode(T, nd, oid, .argument));
        const optional = try codec.encode(?T, value, oid, destination);
        try std.testing.expectEqualDeep(nd, optional);
    }
    const empty_void = try codec.encode(void, {}, pg.VOIDOID, destination);
    try std.testing.expect(!empty_void.isnull and empty_void.value == 0);
    inline for (.{ bool, i16, i32, i64, f32, f64, []const u8, sql.Bytea, sql.Oid, sql.Char, sql.Name, sql.CString }) |T| {
        const absent = try codec.encode(?T, null, sql.describe(T).?.oid, destination);
        try std.testing.expect(absent.isnull and absent.value == 0);
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?T, null, pg.InvalidOid, destination));
    }
    try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?[]const u8, null, pg.INT4OID, destination));
}

pub fn testSqlEncodeCopiesAndLimits() !void {
    const destination = pg.CurrentMemoryContext;
    const maximum = pg.MaxAllocSize - varatt.VARHDRSZ;
    try std.testing.expectEqual(@as(usize, pg.MaxAllocSize), try varlena.checkedSize(maximum));
    try std.testing.expectError(error.SqlValueTooLarge, varlena.checkedSize(maximum + 1));
    try std.testing.expectError(error.SqlValueTooLarge, varlena.checkedSize(std.math.maxInt(usize)));
    // These lengths must be rejected before touching the payload or allocating.
    const oversized = @as([*]const u8, "x")[0..std.math.maxInt(usize)];
    try std.testing.expectError(error.SqlValueTooLarge, varlena.make(destination, oversized));
    try std.testing.expectError(error.SqlValueTooLarge, codec.encode([]const u8, oversized, pg.TEXTOID, destination));
    var text: pg.NullableDatum = undefined;
    var name: pg.NullableDatum = undefined;
    var cstring: pg.NullableDatum = undefined;
    {
        var source = try pgzx.mem.createTempAllocSet("sql encode source", .{ .parent = destination });
        defer source.deinit();
        const bytes = try source.allocator().dupeSentinel(u8, "copied", 0);
        text = try codec.encode(?[]const u8, bytes, pg.TEXTOID, destination);
        name = try codec.encode(?sql.Name, .{ .value = bytes }, pg.NAMEOID, destination);
        cstring = try codec.encode(?sql.CString, .{ .value = bytes }, pg.CSTRINGOID, destination);
        try std.testing.expect(cstring.value != @intFromPtr(bytes.ptr));
        inline for (.{ text, name, cstring }) |nd| {
            try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@ptrFromInt(nd.value)));
        }
        try std.testing.expectEqual(source.context(), pg.CurrentMemoryContext);
        try std.testing.expectError(error.InvalidSqlText, codec.encode([]const u8, "x\x00y", pg.TEXTOID, destination));
        try std.testing.expectError(error.InvalidSqlText, codec.encode(sql.Name, .{ .value = "x\x00y" }, pg.NAMEOID, destination));
        try std.testing.expectError(error.InvalidSqlText, codec.encode(sql.CString, .{ .value = "x\x00y" }, pg.CSTRINGOID, destination));
        try std.testing.expectEqual(source.context(), pg.CurrentMemoryContext);
    }
    const flat = try varlena.detoastPacked(text.value);
    try std.testing.expect(varatt.VARATT_IS_4B_U(flat));
    try std.testing.expectEqualStrings("copied", varlena.payload(flat));
    try std.testing.expectEqualStrings("copied", (try codec.decode(sql.Name, name, pg.NAMEOID, .argument)).value);
    try std.testing.expectEqualStrings("copied", (try codec.decode(sql.CString, cstring, pg.CSTRINGOID, .argument)).value);
    const empty = try codec.encode([]const u8, "", pg.TEXTOID, destination);
    try std.testing.expect(!empty.isnull);
    try std.testing.expectEqualStrings("", varlena.payload(try varlena.detoastPacked(empty.value)));
}

pub fn testSqlMissingCallMetadata() !void {
    const boundary = @import("../pgzx/sql/function.zig");
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(echoText, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(echoText, &call));
    var info: pg.FmgrInfo = std.mem.zeroes(pg.FmgrInfo);
    call.flinfo = &info;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(echoText, &call));
    info.fn_oid = 1;
    info.fn_retset = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(echoText, &call));
    info.fn_retset = false;
    info.fn_strict = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(echoText, &call));
}

var cleaned = false;

pub fn raiseViaSpi(with_args: bool) !void {
    cleaned = false;
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    defer cleaned = true;
    if (with_args) {
        _ = try pgzx.spi.exec("SELECT 1 / $1", .{ .args = .{
            .types = &.{pg.INT4OID},
            .values = &.{try pgzx.datum.toNullableDatum(@as(i32, 0))},
        } });
    } else {
        _ = try pgzx.spi.exec("SELECT 1 / 0", .{});
    }
}

pub fn wasCleaned() bool {
    return cleaned;
}

fn echoBytes(b: ?sql.Bytea) ?sql.Bytea {
    return b;
}
fn echoUuid(id: ?sql.Uuid) ?sql.Uuid {
    return id;
}
fn newBytes() !sql.Bytea {
    return sql.Bytea.fromSlice("\x00\xffz");
}
fn storageKind(d: pg.Datum) i32 {
    const va = @import("../pgzx/varatt.zig");
    const p: *const pg.struct_varlena = @ptrFromInt(d);
    if (va.VARATT_IS_EXTERNAL_ONDISK(p)) return 3;
    if (va.VARATT_IS_4B_C(p)) return 2;
    if (va.VARATT_IS_1B(p)) return 1;
    return 0;
}
fn borrowedBytes() !sql.Bytea {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var r = try s.query("SELECT decode('00ff7a','hex')", .{});
    defer r.deinit();
    if (!r.next()) return error.MissingBytea;
    return r.getBorrowed(sql.Bytea, 1);
}
comptime {
    sql.function("pgzx_echo_bytes", echoBytes);
    sql.function("pgzx_echo_uuid", echoUuid);
    sql.function("pgzx_new_bytes", newBytes);
    pgzx.PG_FUNCTION_V1("pgzx_storage_kind", storageKind);
    sql.function("pgzx_borrowed_bytes", borrowedBytes);
}

pub fn testByteaLifetime() !void {
    var input = [_]u8{ 0, 255, 122 };
    const owned = try sql.Bytea.fromSlice(&input);
    input[1] = 0;
    const nd = try codec.encode(sql.Bytea, owned, pg.BYTEAOID, pg.CurrentMemoryContext);
    try std.testing.expectEqual(@intFromPtr(owned.ptr), nd.value);
    const arg = try codec.decode(sql.Bytea, nd, pg.BYTEAOID, .argument);
    try std.testing.expectEqualSlices(u8, "\x00\xffz", arg.bytes());
    try std.testing.expectEqual(nd.value, (try codec.encode(sql.Bytea, arg, pg.BYTEAOID, pg.CurrentMemoryContext)).value);
    const caller = pg.CurrentMemoryContext;
    var keep = mem.MemoryContextAllocator.init(caller, .{});
    var copied: []u8 = undefined;
    var result: sql.Bytea = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var r = try s.query("SELECT decode('00ff7a','hex')", .{});
        defer r.deinit();
        try std.testing.expect(r.next());
        const view = try r.getBorrowed(sql.Bytea, 1);
        try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Bytea, view, pg.BYTEAOID, caller));
        copied = try view.dupe(keep.allocator());
        result = try r.get(sql.Bytea, 1);
        try std.testing.expectEqual(caller, pg.GetMemoryChunkContext(@constCast(result.ptr)));
        try std.testing.expect(view.ptr != result.ptr);
        var bound = try s.query("SELECT $1", .{ .args = .{ .types = &.{pg.BYTEAOID}, .values = &.{nd} } });
        defer bound.deinit();
        try std.testing.expect(bound.next());
        try std.testing.expectError(error.SqlTypeMismatch, bound.get([]const u8, 1));
        try std.testing.expectEqualSlices(u8, "\x00\xffz", (try bound.get(sql.Bytea, 1)).bytes());
    }
    defer keep.allocator().free(copied);
    try std.testing.expectEqualSlices(u8, "\x00\xffz", copied);
    try std.testing.expectEqualSlices(u8, copied, result.bytes());
    // An unmapped base makes any accidental borrowed-result dereference fail.
    const invalid = sql.Bytea{ .ptr = @ptrFromInt(4), .origin = .borrowed };
    try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Bytea, invalid, pg.BYTEAOID, caller));
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(sql.Bytea, nd, pg.TEXTOID, .argument));
}

pub fn testBinaryRow() !void {
    const Row = struct { id: sql.Uuid, data: ?sql.Bytea, count: i32 };
    const caller = pg.CurrentMemoryContext;
    var first: Row = undefined;
    var borrowed: sql.Uuid = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var rs = try s.queryTyped(Row, "SELECT '00112233-4455-6677-8899-aabbccddeeff'::uuid, " ++
            "CASE WHEN n=1 THEN decode('00ff','hex') END, n FROM generate_series(1,2) n ORDER BY n", .{});
        defer rs.deinit();
        first = (try rs.next()).?;
        try std.testing.expectEqual(1, first.count);
        try std.testing.expectEqual(caller, pg.GetMemoryChunkContext(@constCast(first.data.?.ptr)));
        borrowed = try rs.rows.getBorrowed(sql.Uuid, 1);
        const second = (try rs.next()).?;
        try std.testing.expect(second.data == null and second.count == 2);
        try std.testing.expect((try rs.next()) == null);
    }
    try std.testing.expectEqualSlices(u8, "\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff", &first.id.bytes);
    try std.testing.expectEqualSlices(u8, "\x00\xff", first.data.?.bytes());
    try std.testing.expectEqualSlices(u8, "\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff", &borrowed.bytes);

    const nd = try codec.encode(sql.Uuid, first.id, pg.UUIDOID, caller);
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var rows = try s.query("SELECT $1::uuid = '00112233-4455-6677-8899-aabbccddeeff'::uuid", .{ .args = .{
            .types = &.{pg.UUIDOID},
            .values = &.{nd},
        } });
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expect(try rows.get(bool, 1));
    }
}

pub fn testByteaPromotionAndPackedCopy() !void {
    const destination = pg.CurrentMemoryContext;
    var promoted: pg.NullableDatum = undefined;
    var packed_copy: sql.Bytea = undefined;
    {
        var source = try mem.createTempAllocSet("sql bytea source", .{ .parent = destination });
        defer source.deinit();
        const value = try sql.Bytea.fromSlice("\x00\xffz");
        promoted = try codec.encode(sql.Bytea, value, pg.BYTEAOID, destination);
        try std.testing.expect(promoted.value != @intFromPtr(value.ptr));
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@ptrFromInt(promoted.value)));
        var short: [5]u8 align(4) = undefined;
        varatt.SET_VARSIZE_1B(&short[1], 4);
        @memcpy(short[2..5], "\x00\xffz");
        const nd = pg.NullableDatum{ .value = @intFromPtr(&short[1]), .isnull = false };
        const argument = try codec.decode(sql.Bytea, nd, pg.BYTEAOID, .argument);
        try std.testing.expectEqual(nd.value, @intFromPtr(argument.ptr));
        try std.testing.expectEqual(nd.value, (try codec.encode(sql.Bytea, argument, pg.BYTEAOID, destination)).value);
        packed_copy = try codec.decode(sql.Bytea, nd, pg.BYTEAOID, .{ .copy = destination });
        try std.testing.expect(argument.ptr != packed_copy.ptr);
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(packed_copy.ptr)));
        try std.testing.expectEqual(source.context(), pg.CurrentMemoryContext);
    }
    try std.testing.expectEqualSlices(u8, "\x00\xffz", (try codec.decode(sql.Bytea, promoted, pg.BYTEAOID, .argument)).bytes());
    try std.testing.expectEqualSlices(u8, "\x00\xffz", packed_copy.bytes());
}

pub fn testByteaLargeTransfer() !void {
    const caller = pg.CurrentMemoryContext;
    var keep = mem.MemoryContextAllocator.init(caller, .{});
    var copied: []u8 = undefined;
    var result: sql.Bytea = undefined;
    var view: sql.Bytea = undefined;
    var stored: [2]sql.Bytea = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_bytea_transfer(t text, c bytea, x bytea) ON COMMIT DROP", .{});
        _ = try pgzx.spi.exec("ALTER TABLE pgzx_bytea_transfer ALTER COLUMN t SET STORAGE EXTERNAL", .{});
        _ = try pgzx.spi.exec("ALTER TABLE pgzx_bytea_transfer ALTER COLUMN c SET STORAGE MAIN", .{});
        _ = try pgzx.spi.exec("ALTER TABLE pgzx_bytea_transfer ALTER COLUMN c SET COMPRESSION pglz", .{});
        _ = try pgzx.spi.exec("ALTER TABLE pgzx_bytea_transfer ALTER COLUMN x SET STORAGE EXTERNAL", .{});
        _ = try pgzx.spi.exec("INSERT INTO pgzx_bytea_transfer VALUES (repeat('z',65536), decode(repeat('ab',32768),'hex'), decode(repeat('cd',65536),'hex'))", .{});
        var r = try s.query("SELECT convert_to(t,'UTF8'), c, x FROM pgzx_bytea_transfer", .{});
        defer r.deinit();
        try std.testing.expect(r.next());
        view = try r.getBorrowed(sql.Bytea, 1);
        copied = try view.dupe(keep.allocator());
        result = try r.get(sql.Bytea, 1);
        try std.testing.expect(view.ptr != result.ptr);
        try std.testing.expectEqual(caller, pg.GetMemoryChunkContext(@constCast(result.ptr)));
        inline for (0..2) |i| {
            const detached = try r.getBorrowed(sql.Bytea, i + 2);
            try std.testing.expectEqual(r.scratch.?.context(), pg.GetMemoryChunkContext(@constCast(detached.ptr)));
            stored[i] = try r.get(sql.Bytea, i + 2);
            try std.testing.expect(detached.ptr != stored[i].ptr);
            try std.testing.expectEqual(caller, pg.GetMemoryChunkContext(@constCast(stored[i].ptr)));
        }
        try std.testing.expect(!r.next());
        // next() has invalidated the borrowed view; encoding must not inspect it.
        try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Bytea, view, pg.BYTEAOID, caller));
    }
    defer keep.allocator().free(copied);
    try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Bytea, view, pg.BYTEAOID, caller));
    try std.testing.expectEqual(65536, copied.len);
    for (copied) |byte| try std.testing.expectEqual(@as(u8, 'z'), byte);
    try std.testing.expectEqualSlices(u8, copied, result.bytes());
    inline for (.{ .{ 32768, 0xab }, .{ 65536, 0xcd } }, 0..) |expected, i| {
        try std.testing.expectEqual(expected[0], stored[i].bytes().len);
        for (stored[i].bytes()) |byte| try std.testing.expectEqual(@as(u8, expected[1]), byte);
    }
}
