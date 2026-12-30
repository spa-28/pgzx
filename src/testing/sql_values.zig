const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");
const varatt = @import("../pgzx/varatt.zig");
const varlena = @import("../pgzx/sql/varlena.zig");

const native_types = .{ sql.Jsonb, sql.Numeric, sql.Date, sql.Time, sql.Timestamp, sql.TimestampTz };

pub fn testNativeNumericPrecision() !void {
    const n = try sql.Numeric.parse("9007199254740993.0100");
    try std.testing.expectEqualStrings("9007199254740993.0100", try n.toText());
    const independent = try n.copy();
    try std.testing.expect(independent.ptr != n.ptr);
    try std.testing.expectEqualStrings("9007199254740993.0100", try independent.toText());
    inline for (.{ "NaN", "Infinity", "-Infinity", "0.0000" }) |text|
        try std.testing.expectEqualStrings(text, try (try sql.Numeric.parse(text)).toText());
    const json = try sql.Jsonb.parse("{\"z\":1, \"a\":2, \"z\":3}");
    try std.testing.expectEqualStrings("{\"a\": 2, \"z\": 3}", try json.toText());
    const json_copy = try json.copy();
    try std.testing.expect(json_copy.ptr != json.ptr);
    try std.testing.expectEqualStrings(try json.toText(), try json_copy.toText());
}

pub fn testNativeValueColumns() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT 'null'::jsonb, NULL::jsonb, '2000-01-01'::date, '23:59:59.999999'::time", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const json_null = try rows.get(?sql.Jsonb, 1);
    try std.testing.expect(json_null != null);
    try std.testing.expectEqualStrings("null", try json_null.?.toText());
    try std.testing.expect((try rows.get(?sql.Jsonb, 2)) == null);
    try std.testing.expectEqual(0, (try rows.get(sql.Date, 3)).value);
    try std.testing.expectEqual(86_399_999_999, (try rows.get(sql.Time, 4)).value);
}

pub fn testNativeValueIdentityAndTextValidation() !void {
    const destination = pg.CurrentMemoryContext;
    const absent = pg.NullableDatum{ .value = 0, .isnull = true };
    const invalid = pg.NullableDatum{ .value = 1, .isnull = false };
    const oversized = @as([*]const u8, "x")[0..std.math.maxInt(usize)];
    inline for (native_types) |T| {
        const d = sql.describe(T).?;
        try std.testing.expect(sql.describe(?T).?.nullable);
        try std.testing.expectEqual(d.oid, sql.describe(?T).?.oid);
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(T, invalid, pg.TEXTOID, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?T, absent, pg.TEXTOID, .argument));
        try std.testing.expectError(error.UnexpectedNullValue, codec.decode(T, absent, d.oid, .argument));
        try std.testing.expect((try codec.decode(?T, absent, d.oid, .argument)) == null);
        try std.testing.expect((try codec.encode(?T, null, d.oid, destination)).isnull);
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?T, null, pg.TEXTOID, destination));
        try std.testing.expectError(error.SqlValueTooLarge, T.parse(oversized));
        try std.testing.expectError(error.InvalidSqlText, T.parse("1\x00ignored"));
        if (pg.GetDatabaseEncoding() == pg.PG_UTF8)
            try std.testing.expectError(error.InvalidSqlText, T.parse("\xff"));
    }
    inline for (.{ sql.Jsonb, sql.Numeric }) |T| {
        const d = sql.describe(T).?;
        const zero = pg.NullableDatum{ .value = 0, .isnull = false };
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(T, zero, d.oid, .argument));
        const stale = T{ .ptr = @ptrFromInt(4), .origin = .borrowed };
        try std.testing.expectError(error.BorrowedResult, codec.encode(T, stale, d.oid, destination));
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(T, stale, pg.TEXTOID, destination));
    }
}

pub fn testNativeTemporalUnitsAndBounds() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("SET LOCAL TIME ZONE 'UTC'; SET LOCAL DateStyle TO 'ISO, YMD'", .{});
    inline for (.{
        .{ sql.Date, "2000-01-01", 0 },
        .{ sql.Date, "1999-12-31", -1 },
        .{ sql.Date, "0001-01-01 BC", -730485 },
        .{ sql.Time, "23:59:59.999999", 86_399_999_999 },
        .{ sql.Time, "24:00:00", 86_400_000_000 },
        .{ sql.Timestamp, "1999-12-31 23:59:59.999999", -1 },
        .{ sql.Timestamp, "2000-01-01 00:00:00", 0 },
        .{ sql.TimestampTz, "2000-01-01 00:00:00+00", 0 },
    }) |e| {
        const value = try e[0].parse(e[1]);
        try std.testing.expectEqual(e[2], value.value);
        try std.testing.expectEqualStrings(e[1], try value.toText());
        const nd = try codec.encode(e[0], value, sql.describe(e[0]).?.oid, pg.CurrentMemoryContext);
        try std.testing.expectEqualDeep(value, try codec.decode(e[0], nd, sql.describe(e[0]).?.oid, .argument));
    }
    try std.testing.expectEqual(0, (try sql.TimestampTz.parse("2000-01-01 02:00:00+02")).value);
    // Timestamp without zone deliberately ignores the offset, as PostgreSQL does.
    try std.testing.expectEqual(7_200_000_000, (try sql.Timestamp.parse("2000-01-01 02:00:00+02")).value);
    inline for (.{ sql.Date, sql.Timestamp, sql.TimestampTz }) |T| {
        inline for (.{ "-infinity", "infinity" }) |text| {
            const value = try T.parse(text);
            try std.testing.expectEqualStrings(text, try value.toText());
            _ = try codec.encode(T, value, sql.describe(T).?.oid, pg.CurrentMemoryContext);
        }
    }
    // Finite endpoints are inclusive at the lower end and exclusive at the upper.
    inline for (.{
        .{ sql.Date, pg.DATETIME_MIN_JULIAN - pg.POSTGRES_EPOCH_JDATE },
        .{ sql.Date, pg.DATE_END_JULIAN - pg.POSTGRES_EPOCH_JDATE - 1 },
        .{ sql.Time, 0 },
        .{ sql.Time, pg.USECS_PER_DAY },
        .{ sql.Timestamp, pg.MIN_TIMESTAMP },
        .{ sql.Timestamp, pg.END_TIMESTAMP - 1 },
        .{ sql.TimestampTz, pg.MIN_TIMESTAMP },
        .{ sql.TimestampTz, pg.END_TIMESTAMP - 1 },
    }) |e| {
        const value = e[0]{ .value = e[1] };
        const text = try value.toText();
        try std.testing.expectEqual(value.value, (try e[0].parse(text)).value);
    }
}

pub fn testNativePackedPromotion() !void {
    const destination = pg.CurrentMemoryContext;
    inline for (.{ .{ sql.Jsonb, "{\"a\": 1}" }, .{ sql.Numeric, "9007199254740993.0100" } }) |e| {
        const T = e[0];
        const oid = sql.describe(T).?.oid;
        var promoted: pg.NullableDatum = undefined;
        var copied: T = undefined;
        {
            var source = try pgzx.mem.createTempAllocSet("native packed source", .{ .parent = destination });
            defer source.deinit();
            const value = try T.parse(e[1]);
            promoted = try codec.encode(T, value, oid, destination);
            try std.testing.expect(promoted.value != @intFromPtr(value.ptr));
            try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@ptrFromInt(promoted.value)));
            const payload = varlena.payload(value.ptr);
            var short: [129]u8 align(4) = undefined;
            try std.testing.expect(payload.len + 1 <= 127);
            varatt.SET_VARSIZE_1B(&short[1], payload.len + 1);
            @memcpy(short[2 .. 2 + payload.len], payload);
            const nd = pg.NullableDatum{ .value = @intFromPtr(&short[1]), .isnull = false };
            const argument = try codec.decode(T, nd, oid, .argument);
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(argument.ptr) % 4);
            try std.testing.expect(varatt.VARATT_IS_4B_U(argument.ptr));
            try std.testing.expectEqualStrings(e[1], try argument.toText());
            try std.testing.expectEqual(@intFromPtr(argument.ptr), (try codec.encode(T, argument, oid, destination)).value);
            copied = try codec.decode(T, nd, oid, .{ .copy = destination });
            try std.testing.expect(copied.ptr != argument.ptr);
            try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(copied.ptr)));
        }
        try std.testing.expectEqualStrings(e[1], try copied.toText());
        try std.testing.expectEqualStrings(e[1], try (try codec.decode(T, promoted, oid, .argument)).toText());
    }
}

pub fn testNativeSpiOwnership() !void {
    const destination = pg.CurrentMemoryContext;
    const Record = struct { json: sql.Jsonb, number: sql.Numeric, date: sql.Date, time: sql.Time, stamp: sql.Timestamp, zoned: sql.TimestampTz };
    var retained: Record = undefined;
    var promoted_json: sql.Jsonb = undefined;
    var promoted_number: sql.Numeric = undefined;
    var borrowed_json: sql.Jsonb = undefined;
    var borrowed_number: sql.Numeric = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var rows = try s.queryTyped(Record, "SELECT '{\"a\":1}'::jsonb, '9007199254740993.0100'::numeric, " ++
            "'1999-12-31'::date, '23:59:59.999999'::time, '1999-12-31 23:59:59.999999'::timestamp, " ++
            "'2000-01-01 02:00:00+02'::timestamptz", .{});
        defer rows.deinit();
        retained = (try rows.next()).?;
        borrowed_json = try rows.rows.getBorrowed(sql.Jsonb, 1);
        borrowed_number = try rows.rows.getBorrowed(sql.Numeric, 2);
        try std.testing.expect(borrowed_json.origin == .borrowed and borrowed_number.origin == .borrowed);
        try std.testing.expect(retained.json.ptr != borrowed_json.ptr and retained.number.ptr != borrowed_number.ptr);
        try std.testing.expectEqualStrings("{\"a\": 1}", try borrowed_json.toText());
        try std.testing.expectEqualStrings("9007199254740993.0100", try borrowed_number.toText());
        {
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            promoted_json = try borrowed_json.copy();
            promoted_number = try borrowed_number.copy();
        }
        try std.testing.expect(promoted_json.ptr != borrowed_json.ptr and promoted_number.ptr != borrowed_number.ptr);
        try std.testing.expect((try rows.next()) == null);
        try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Jsonb, borrowed_json, pg.JSONBOID, destination));
        try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Numeric, borrowed_number, pg.NUMERICOID, destination));
    }
    inline for (.{ retained.json.ptr, retained.number.ptr, promoted_json.ptr, promoted_number.ptr }) |ptr|
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(ptr)));
    try std.testing.expectEqualStrings("{\"a\": 1}", try retained.json.toText());
    try std.testing.expectEqualStrings("9007199254740993.0100", try retained.number.toText());
    try std.testing.expectEqualStrings(try retained.json.toText(), try promoted_json.toText());
    try std.testing.expectEqualStrings(try retained.number.toText(), try promoted_number.toText());
    try std.testing.expectEqual(-1, retained.date.value);
    try std.testing.expectEqual(86_399_999_999, retained.time.value);
    try std.testing.expectEqual(-1, retained.stamp.value);
    try std.testing.expectEqual(0, retained.zoned.value);
    try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Jsonb, borrowed_json, pg.JSONBOID, destination));
    try std.testing.expectError(error.BorrowedResult, codec.encode(sql.Numeric, borrowed_number, pg.NUMERICOID, destination));
}

pub fn testNativeToastedCopies() !void {
    const destination = pg.CurrentMemoryContext;
    var jsons: [2]sql.Jsonb = undefined;
    var numbers: [2]sql.Numeric = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_native_toast(c jsonb, x jsonb, n numeric, e numeric) ON COMMIT DROP; " ++
            "ALTER TABLE pgzx_native_toast ALTER COLUMN c SET STORAGE MAIN; " ++
            "ALTER TABLE pgzx_native_toast ALTER COLUMN c SET COMPRESSION pglz; " ++
            "ALTER TABLE pgzx_native_toast ALTER COLUMN x SET STORAGE EXTERNAL; " ++
            "ALTER TABLE pgzx_native_toast ALTER COLUMN n SET STORAGE MAIN; " ++
            "ALTER TABLE pgzx_native_toast ALTER COLUMN n SET COMPRESSION pglz; " ++
            "ALTER TABLE pgzx_native_toast ALTER COLUMN e SET STORAGE EXTERNAL; " ++
            "INSERT INTO pgzx_native_toast SELECT j,j,n,n FROM " ++
            "(SELECT jsonb_build_object('k',repeat('z',20000)) j, repeat('1234567890',2000)::numeric n) v", .{});
        var rows = try s.query("SELECT c,x,n,e FROM pgzx_native_toast", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        inline for (0..2) |i| {
            const j = try rows.getBorrowed(sql.Jsonb, i + 1);
            const n = try rows.getBorrowed(sql.Numeric, i + 3);
            try std.testing.expectEqual(rows.scratch.?.context(), pg.GetMemoryChunkContext(@constCast(j.ptr)));
            try std.testing.expectEqual(rows.scratch.?.context(), pg.GetMemoryChunkContext(@constCast(n.ptr)));
            try std.testing.expect(varatt.VARATT_IS_4B_U(j.ptr) and varatt.VARATT_IS_4B_U(n.ptr));
            jsons[i] = try rows.get(sql.Jsonb, i + 1);
            numbers[i] = try rows.get(sql.Numeric, i + 3);
            try std.testing.expect(jsons[i].ptr != j.ptr and numbers[i].ptr != n.ptr);
        }
    }
    inline for (0..2) |i| {
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(jsons[i].ptr)));
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(numbers[i].ptr)));
        const json = try jsons[i].toText();
        try std.testing.expectEqual(20009, json.len);
        try std.testing.expectEqualStrings("{\"k\": \"", json[0..7]);
        try std.testing.expectEqualStrings("\"}", json[20007..]);
        for (json[7..20007]) |byte| try std.testing.expectEqual(@as(u8, 'z'), byte);
        const number = try numbers[i].toText();
        try std.testing.expectEqual(20000, number.len);
        for (number, 0..) |byte, j| try std.testing.expectEqual("1234567890"[j % 10], byte);
    }
}

var parse_cleaned = false;
fn wasParseCleaned() bool {
    return parse_cleaned;
}

comptime {
    sql.function("pgzx_values_cleaned", wasParseCleaned);
    for (.{
        .{ sql.Jsonb, "jsonb" }, .{ sql.Numeric, "numeric" },     .{ sql.Date, "date" },
        .{ sql.Time, "time" },   .{ sql.Timestamp, "timestamp" }, .{ sql.TimestampTz, "timestamptz" },
    }) |e| {
        const T = e[0];
        const Callbacks = struct {
            fn identity(value: ?T) ?T {
                return value;
            }
            fn parse(text: []const u8) !T {
                parse_cleaned = false;
                defer parse_cleaned = true;
                return T.parse(text);
            }
        };
        sql.function("pgzx_values_echo_" ++ e[1], Callbacks.identity);
        sql.function("pgzx_values_parse_" ++ e[1], Callbacks.parse);
    }
    for (.{ .{ sql.Jsonb, "jsonb", "'null'::jsonb" }, .{ sql.Numeric, "numeric", "1.0100::numeric" } }) |e| {
        const T = e[0];
        const Callbacks = struct {
            fn borrowed() !T {
                const s = try pgzx.spi.connect();
                defer pgzx.spi.finish();
                var rows = try s.query("SELECT " ++ e[2], .{});
                defer rows.deinit();
                if (!rows.next()) return error.MissingNativeValue;
                return rows.getBorrowed(T, 1);
            }
        };
        sql.function("pgzx_values_borrowed_" ++ e[1], Callbacks.borrowed);
    }
    for (.{
        .{ sql.Date, "date", pg.DATETIME_MIN_JULIAN - pg.POSTGRES_EPOCH_JDATE - 1, pg.DATE_END_JULIAN - pg.POSTGRES_EPOCH_JDATE },
        .{ sql.Time, "time", -1, pg.USECS_PER_DAY + 1 },
        .{ sql.Timestamp, "timestamp", pg.MIN_TIMESTAMP - 1, pg.END_TIMESTAMP },
        .{ sql.TimestampTz, "timestamptz", pg.MIN_TIMESTAMP - 1, pg.END_TIMESTAMP },
    }) |e| {
        const Callbacks = struct {
            fn invalid(upper: bool) e[0] {
                return .{ .value = if (upper) e[3] else e[2] };
            }
        };
        sql.function("pgzx_values_invalid_" ++ e[1], Callbacks.invalid);
    }
}
