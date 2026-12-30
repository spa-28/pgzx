const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");
const varlena = @import("../pgzx/sql/varlena.zig");
const varatt = @import("../pgzx/varatt.zig");

pub fn testArrayShapeNullPositionsAndEmpty() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT '[0:1][-2:-1]={{1,NULL},{3,4}}'::int4[], '{}'::text[], NULL::int4[]", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const value = try rows.get(sql.Array(i32), 1);
    try std.testing.expectEqualSlices(i32, &.{ 2, 2 }, value.dimensions);
    try std.testing.expectEqualSlices(i32, &.{ 0, -2 }, value.lower_bounds);
    try std.testing.expectEqualSlices(?i32, &.{ 1, null, 3, 4 }, value.elements);
    const empty = (try rows.get(?sql.Array([]const u8), 2)).?;
    try std.testing.expectEqual(0, empty.dimensions.len);
    try std.testing.expectEqual(0, empty.lower_bounds.len);
    try std.testing.expectEqual(0, empty.elements.len);
    try std.testing.expect((try rows.get(?sql.Array(i32), 3)) == null);
}

pub fn testArrayValidationBeforeAccess() !void {
    const A = sql.Array(i32);
    try std.testing.expectError(error.InvalidArrayShape, A.init(&.{2}, &.{}, &.{ 1, 2 }));
    try std.testing.expectError(error.InvalidArrayShape, A.init(&.{2}, &.{1}, &.{1}));
    try std.testing.expectError(error.InvalidArrayShape, A.init(&.{-1}, &.{1}, &.{}));
    try std.testing.expectError(error.InvalidArrayShape, A.init(&.{}, &.{}, &.{1}));
    try std.testing.expectError(error.SqlValueTooLarge, A.init(&.{1}, &.{std.math.maxInt(i32)}, &.{1}));
    try std.testing.expectError(error.SqlValueTooLarge, A.init(&.{ std.math.maxInt(i32), 2 }, &.{ 0, 0 }, &.{}));
    const huge_shape = @as([*]const i32, @ptrFromInt(4))[0..std.math.maxInt(usize)];
    try std.testing.expectError(error.SqlValueTooLarge, A.init(huge_shape, huge_shape, &.{}));
    const huge_elements = @as([*]const ?i32, @ptrFromInt(8))[0..std.math.maxInt(usize)];
    try std.testing.expectError(error.SqlValueTooLarge, A.init(&.{1}, &.{1}, huge_elements));
    const empty = try A.init(&.{0}, &.{-2}, &.{});
    try std.testing.expectEqual(0, empty.dimensions.len);
    const one = try A.init(&.{3}, &.{-2}, &.{ 1, null, 3 });
    const encoded = try codec.encode(A, one, pg.INT4ARRAYOID, pg.CurrentMemoryContext);
    const read = try codec.decode(A, encoded, pg.INT4ARRAYOID, .argument);
    try std.testing.expectEqualSlices(i32, &.{3}, read.dimensions);
    try std.testing.expectEqualSlices(i32, &.{-2}, read.lower_bounds);
    try std.testing.expectEqualSlices(?i32, &.{ 1, null, 3 }, read.elements);
    const invalid = A{ .dimensions = &.{2}, .lower_bounds = &.{1}, .elements = &.{1} };
    try std.testing.expectError(error.InvalidArrayShape, codec.encode(A, invalid, pg.INT4ARRAYOID, pg.CurrentMemoryContext));
}

pub fn testArrayDescriptorsAndOidGuards() !void {
    const Fake = struct {
        pub const Element = i32;
    };
    const FakeVoid = struct {
        pub const Element = void;
    };
    try std.testing.expect(sql.describe(Fake) == null);
    try std.testing.expect(sql.describe(FakeVoid) == null);
    inline for (.{
        .{ bool, pg.BOOLARRAYOID },               .{ i16, pg.INT2ARRAYOID },                    .{ i32, pg.INT4ARRAYOID },        .{ i64, pg.INT8ARRAYOID },
        .{ f32, pg.FLOAT4ARRAYOID },              .{ f64, pg.FLOAT8ARRAYOID },                  .{ []const u8, pg.TEXTARRAYOID }, .{ sql.Bytea, pg.BYTEAARRAYOID },
        .{ sql.Uuid, pg.UUIDARRAYOID },           .{ sql.Oid, pg.OIDARRAYOID },                 .{ sql.Char, pg.CHARARRAYOID },   .{ sql.Name, pg.NAMEARRAYOID },
        .{ sql.Jsonb, pg.JSONBARRAYOID },         .{ sql.Numeric, pg.NUMERICARRAYOID },         .{ sql.Date, pg.DATEARRAYOID },   .{ sql.Time, pg.TIMEARRAYOID },
        .{ sql.Timestamp, pg.TIMESTAMPARRAYOID }, .{ sql.TimestampTz, pg.TIMESTAMPTZARRAYOID },
    }) |e| {
        const A = sql.Array(e[0]);
        try std.testing.expectEqual(@as(pg.Oid, e[1]), sql.describe(A).?.oid);
        try std.testing.expect(sql.describe(?A).?.nullable);
        const absent = pg.NullableDatum{ .value = 0, .isnull = true };
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?A, absent, pg.TEXTOID, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(A, .{ .value = 1, .isnull = false }, pg.TEXTOID, .argument));
        try std.testing.expectError(error.UnexpectedNullValue, codec.decode(A, absent, e[1], .argument));
        try std.testing.expect((try codec.decode(?A, absent, e[1], .argument)) == null);
        try std.testing.expect((try codec.encode(?A, null, e[1], pg.CurrentMemoryContext)).isnull);
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?A, null, pg.TEXTOID, pg.CurrentMemoryContext));
    }
    const wrong_element = try pgzx.err.wrap(pg.construct_empty_array, .{pg.TEXTOID});
    defer pg.pfree(wrong_element);
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(sql.Array(i32), .{ .value = @intFromPtr(wrong_element), .isnull = false }, pg.INT4ARRAYOID, .argument));
    const stale = sql.Array(sql.Bytea){
        .dimensions = @as([*]const i32, @ptrFromInt(4))[0..1],
        .lower_bounds = @as([*]const i32, @ptrFromInt(4))[0..1],
        .elements = @as([*]const ?sql.Bytea, @ptrFromInt(8))[0..1],
        .origin = .borrowed,
    };
    try std.testing.expectError(error.BorrowedResult, codec.encode(@TypeOf(stale), stale, pg.BYTEAARRAYOID, pg.CurrentMemoryContext));
    inline for (.{ sql.Bytea, sql.Jsonb, sql.Numeric }) |T| {
        const nested_stale = try sql.Array(T).init(&.{1}, &.{1}, &.{T{ .ptr = @ptrFromInt(4), .origin = .borrowed }});
        try std.testing.expectError(error.BorrowedResult, codec.encode(@TypeOf(nested_stale), nested_stale, sql.describe(@TypeOf(nested_stale)).?.oid, pg.CurrentMemoryContext));
    }
}

pub fn testArrayScalarWrappersAndNativeValues() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const uuid = sql.Uuid{ .bytes = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } };
    inline for (.{
        .{ bool, true, "ARRAY[true,NULL,false]" },                                                                                .{ i16, @as(i16, 7), "ARRAY[7,NULL,8]::int2[]" },
        .{ i64, @as(i64, 9007199254740993), "ARRAY[9007199254740993,NULL,8]::int8[]" },                                           .{ f32, @as(f32, 1.25), "ARRAY[1.25,NULL,8]::float4[]" },
        .{ f64, @as(f64, -1.5), "ARRAY[-1.5,NULL,8]::float8[]" },                                                                 .{ sql.Oid, sql.Oid{ .value = 42 }, "ARRAY[42,NULL,8]::oid[]" },
        .{ sql.Char, sql.Char{ .value = 'a' }, "ARRAY['a',NULL,'b']::\"char\"[]" },                                               .{ sql.Name, sql.Name{ .value = "first" }, "ARRAY['first',NULL,'last']::name[]" },
        .{ []const u8, @as([]const u8, "first"), "ARRAY['first',NULL,'last']::text[]" },                                          .{ sql.Bytea, try sql.Bytea.fromSlice(&.{ 0, 255, 0 }), "ARRAY[decode('00ff00','hex'),NULL,decode('01','hex')]" },
        .{ sql.Uuid, uuid, "ARRAY['00010203-0405-0607-0809-0a0b0c0d0e0f',NULL,'ffffffff-ffff-ffff-ffff-ffffffffffff']::uuid[]" }, .{ sql.Jsonb, try sql.Jsonb.parse("null"), "ARRAY['null',NULL,'{}']::jsonb[]" },
        .{ sql.Numeric, try sql.Numeric.parse("9007199254740993.0100"), "ARRAY[9007199254740993.0100,NULL,-2]::numeric[]" },      .{ sql.Date, sql.Date{ .value = -1 }, "ARRAY['1999-12-31',NULL,'infinity']::date[]" },
        .{ sql.Time, sql.Time{ .value = 86_399_999_999 }, "ARRAY['23:59:59.999999',NULL,'24:00:00']::time[]" },                   .{ sql.Timestamp, sql.Timestamp{ .value = -1 }, "ARRAY['1999-12-31 23:59:59.999999',NULL,'infinity']::timestamp[]" },
        .{ sql.TimestampTz, sql.TimestampTz{ .value = 0 }, "ARRAY['2000-01-01 02:00:00+02',NULL,'-infinity']::timestamptz[]" },
    }) |e| {
        const T = e[0];
        const A = sql.Array(T);
        var rows = try s.query("SELECT " ++ e[2], .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        const read = try rows.get(A, 1);
        try std.testing.expectEqual(3, read.elements.len);
        try std.testing.expect(read.elements[1] == null);
        if (T == sql.Bytea) {
            try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, read.elements[0].?.bytes());
        } else if (T == sql.Jsonb or T == sql.Numeric) {
            try std.testing.expectEqualStrings(try e[1].toText(), try read.elements[0].?.toText());
        } else {
            try std.testing.expectEqualDeep(e[1], read.elements[0].?);
        }
        const nd = try codec.encode(A, read, sql.describe(A).?.oid, pg.CurrentMemoryContext);
        var comparison = try s.query("SELECT $1 IS NOT DISTINCT FROM " ++ e[2], .{ .args = .{ .types = &.{sql.describe(A).?.oid}, .values = &.{nd} } });
        defer comparison.deinit();
        try std.testing.expect(comparison.next());
        try std.testing.expect(try comparison.get(bool, 1));
    }
}

pub fn testArrayCopiesAndBorrowedLifetimes() !void {
    const destination = pg.CurrentMemoryContext;
    inline for (.{
        .{ []const u8, "ARRAY['first',NULL,'last']::text[]" },
        .{ sql.Name, "ARRAY['first',NULL,'last']::name[]" },
        .{ sql.Bytea, "ARRAY[decode('00ff00','hex'),NULL,decode('01','hex')]" },
        .{ sql.Jsonb, "ARRAY['null',NULL,'{\"a\":1}']::jsonb[]" },
        .{ sql.Numeric, "ARRAY[9007199254740993.0100,NULL,1.0100]::numeric[]" },
    }) |e| {
        const T = e[0];
        const A = sql.Array(T);
        var copied: A = undefined;
        var promoted: A = undefined;
        var borrowed: A = undefined;
        var nested: ?T = null;
        {
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var rows = try s.query("SELECT " ++ e[1], .{});
            defer rows.deinit();
            try std.testing.expect(rows.next());
            borrowed = try rows.getBorrowed(A, 1);
            try std.testing.expect(borrowed.origin == .borrowed);
            copied = try rows.get(A, 1);
            {
                const old = pg.MemoryContextSwitchTo(destination);
                defer _ = pg.MemoryContextSwitchTo(old);
                promoted = try borrowed.copy();
            }
            try std.testing.expect(copied.elements.ptr != borrowed.elements.ptr);
            try std.testing.expect(promoted.elements.ptr != borrowed.elements.ptr);
            try std.testing.expect(promoted.dimensions.ptr != borrowed.dimensions.ptr);
            try std.testing.expect(promoted.lower_bounds.ptr != borrowed.lower_bounds.ptr);
            if (T == sql.Bytea or T == sql.Jsonb or T == sql.Numeric) {
                nested = borrowed.elements[0];
                try std.testing.expect(nested.?.origin == .borrowed);
                try std.testing.expect(copied.elements[0].?.ptr != nested.?.ptr);
                try std.testing.expect(promoted.elements[0].?.ptr != nested.?.ptr);
            } else if (T == sql.Name) {
                try std.testing.expect(copied.elements[0].?.value.ptr != borrowed.elements[0].?.value.ptr);
                try std.testing.expect(promoted.elements[0].?.value.ptr != borrowed.elements[0].?.value.ptr);
            } else {
                try std.testing.expect(copied.elements[0].?.ptr != borrowed.elements[0].?.ptr);
                try std.testing.expect(promoted.elements[0].?.ptr != borrowed.elements[0].?.ptr);
            }
            try std.testing.expect(!rows.next());
            try std.testing.expectError(error.BorrowedResult, codec.encode(A, borrowed, sql.describe(A).?.oid, destination));
        }
        try std.testing.expectEqualSlices(i32, &.{3}, promoted.dimensions);
        try std.testing.expectEqualSlices(i32, &.{1}, promoted.lower_bounds);
        inline for (.{ copied, promoted }) |retained| {
            try std.testing.expect(retained.elements[1] == null);
            try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(retained.elements.ptr)));
            const nd = try codec.encode(A, retained, sql.describe(A).?.oid, destination);
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var rows = try s.query("SELECT $1 IS NOT DISTINCT FROM " ++ e[1], .{ .args = .{ .types = &.{sql.describe(A).?.oid}, .values = &.{nd} } });
            defer rows.deinit();
            try std.testing.expect(rows.next());
            try std.testing.expect(try rows.get(bool, 1));
        }
        if (T == sql.Bytea or T == sql.Jsonb or T == sql.Numeric) {
            const stale_element = try A.init(&.{1}, &.{1}, &.{nested});
            try std.testing.expectError(error.BorrowedResult, codec.encode(A, stale_element, sql.describe(A).?.oid, destination));
        }
    }
}

pub fn testArrayPackedAndToastedStorage() !void {
    const destination = pg.CurrentMemoryContext;
    const A = sql.Array([]const u8);
    var retained: [2]A = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_array_toast(c text[], x text[]) ON COMMIT DROP; " ++
            "ALTER TABLE pgzx_array_toast ALTER COLUMN c SET STORAGE MAIN; " ++
            "ALTER TABLE pgzx_array_toast ALTER COLUMN c SET COMPRESSION pglz; " ++
            "ALTER TABLE pgzx_array_toast ALTER COLUMN x SET STORAGE EXTERNAL; " ++
            "INSERT INTO pgzx_array_toast SELECT a,a FROM (SELECT ARRAY[repeat('z',20000),NULL,'last'] a) v", .{});
        var rows = try s.query("SELECT c,x FROM pgzx_array_toast", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        inline for (0..2) |i| {
            const borrowed = try rows.getBorrowed(A, i + 1);
            try std.testing.expectEqual(20000, borrowed.elements[0].?.len);
            retained[i] = try rows.get(A, i + 1);
            try std.testing.expect(retained[i].elements[0].?.ptr != borrowed.elements[0].?.ptr);
        }
    }
    for (retained) |value| {
        try std.testing.expectEqual(20000, value.elements[0].?.len);
        for (value.elements[0].?) |byte| try std.testing.expectEqual(@as(u8, 'z'), byte);
        try std.testing.expect(value.elements[1] == null);
        try std.testing.expectEqualStrings("last", value.elements[2].?);
    }
    // Force a short, unaligned outer header. PostgreSQL must fully detoast it.
    const small = try sql.Array(i32).init(&.{1}, &.{-2}, &.{7});
    const nd = try codec.encode(@TypeOf(small), small, pg.INT4ARRAYOID, destination);
    const payload = varlena.payload(@ptrFromInt(nd.value));
    var short: [129]u8 align(4) = undefined;
    varatt.SET_VARSIZE_1B(&short[1], payload.len + 1);
    @memcpy(short[2 .. 2 + payload.len], payload);
    const packed_value = pg.NullableDatum{ .value = @intFromPtr(&short[1]), .isnull = false };
    const copy = try codec.decode(@TypeOf(small), packed_value, pg.INT4ARRAYOID, .{ .copy = destination });
    try std.testing.expectEqualSlices(i32, &.{-2}, copy.lower_bounds);
    try std.testing.expectEqualSlices(?i32, &.{7}, copy.elements);
}

pub fn testArrayWriteReclaimsDetoastTemporaries() !void {
    var context = try pgzx.mem.createTempAllocSet("array transient test", .{ .parent = pg.CurrentMemoryContext });
    defer context.deinit();
    var short: [102]u8 = @splat('z');
    varatt.SET_VARSIZE_1B(&short[1], 101);
    const elements: [512]?sql.Bytea = @splat(.{ .ptr = @ptrCast(&short[1]), .origin = .argument });
    const array = try sql.Array(sql.Bytea).init(&.{512}, &.{1}, &elements);
    const before = pg.MemoryContextMemAllocated(context.current.context(), false);
    for (0..24) |_| {
        const nd = try codec.encode(@TypeOf(array), array, pg.BYTEAARRAYOID, context.current.context());
        pg.pfree(@ptrFromInt(nd.value));
    }
    const after = pg.MemoryContextMemAllocated(context.current.context(), false);
    // Native short-header expansions are transient, not one retained per item.
    try std.testing.expect(after <= before + 128 * 1024);
}

pub fn testArrayInitDeepCopyAndTypedRows() !void {
    var dimensions = [_]i32{ 2, 2 };
    var lower_bounds = [_]i32{ 0, -2 };
    var text = [_]u8{ 'f', 'i', 'r', 's', 't' };
    var elements = [_]?sql.Name{ .{ .value = &text }, null, .{ .value = "third" }, .{ .value = "fourth" } };
    const source = try sql.Array(sql.Name).init(&dimensions, &lower_bounds, &elements);
    const copied = try source.copy();
    dimensions[0] = 4;
    lower_bounds[0] = 99;
    text[0] = 'x';
    elements[2] = null;
    try std.testing.expectEqualSlices(i32, &.{ 2, 2 }, copied.dimensions);
    try std.testing.expectEqualSlices(i32, &.{ 0, -2 }, copied.lower_bounds);
    try std.testing.expectEqualStrings("first", copied.elements[0].?.value);
    try std.testing.expect(copied.elements[1] == null);
    try std.testing.expectEqualStrings("third", copied.elements[2].?.value);
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    const Record = struct { array: sql.Array(i32), absent: ?sql.Array(i32) };
    var rows = try s.queryTyped(Record, "SELECT '[0:1][-2:-1]={{1,NULL},{3,4}}'::int4[], NULL::int4[]", .{});
    defer rows.deinit();
    const read = (try rows.next()).?;
    try std.testing.expectEqualSlices(i32, &.{ 2, 2 }, read.array.dimensions);
    try std.testing.expectEqualSlices(i32, &.{ 0, -2 }, read.array.lower_bounds);
    try std.testing.expectEqualSlices(?i32, &.{ 1, null, 3, 4 }, read.array.elements);
    try std.testing.expect(read.absent == null);
    var scalar = try s.queryTyped(sql.Array(i32), "SELECT ARRAY[1,NULL,3]", .{});
    defer scalar.deinit();
    try std.testing.expectEqualSlices(?i32, &.{ 1, null, 3 }, (try scalar.next()).?.elements);
}

comptime {
    for (.{
        .{ i32, "int4" },                .{ []const u8, "text" },             .{ sql.Bytea, "bytea" }, .{ sql.Uuid, "uuid" },
        .{ sql.Jsonb, "jsonb" },         .{ sql.Numeric, "numeric" },         .{ sql.Date, "date" },   .{ sql.Time, "time" },
        .{ sql.Timestamp, "timestamp" }, .{ sql.TimestampTz, "timestamptz" },
    }) |e| {
        const A = sql.Array(e[0]);
        const Callbacks = struct {
            fn identity(value: ?A) ?A {
                return value;
            }
        };
        sql.function("pgzx_arrays_echo_" ++ e[1], Callbacks.identity);
    }
    const Borrowed = struct {
        fn result() !sql.Array(sql.Jsonb) {
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var rows = try s.query("SELECT ARRAY['null',NULL,'{}']::jsonb[]", .{});
            defer rows.deinit();
            if (!rows.next()) return error.MissingArray;
            return rows.getBorrowed(sql.Array(sql.Jsonb), 1);
        }
    };
    sql.function("pgzx_arrays_borrowed", Borrowed.result);
}
