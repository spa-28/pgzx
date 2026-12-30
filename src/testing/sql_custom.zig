const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");

const UuidCodec = struct {
    pub const Value = [16]u8;
    pub const storage: sql.StorageLayout = .{ .length = 16, .alignment = .char };
    pub fn decode(bytes: []const u8) !Value {
        return bytes[0..16].*;
    }
    pub fn encode(value: Value) ![]const u8 {
        return pgzx.mem.PGCurrentContextAllocator.dupe(u8, &value);
    }
};
const CustomUuid = sql.Custom(.{ .schema = "pg_catalog", .name = "uuid" }, UuidCodec);

const TokenCodec = struct {
    pub const Value = i32;
    pub const storage: sql.StorageLayout = .{ .length = 4, .alignment = .int };
    pub fn decode(bytes: []const u8) !Value {
        var bits: u32 = 0;
        for (bytes) |b| bits = (bits << 8) | b;
        return @bitCast(bits);
    }
    pub fn encode(value: Value) ![]const u8 {
        const bits: u32 = @bitCast(value);
        return pgzx.mem.PGCurrentContextAllocator.dupe(u8, &.{ @truncate(bits >> 24), @truncate(bits >> 16), @truncate(bits >> 8), @truncate(bits) });
    }
    pub fn parse(text: []const u8) !Value {
        const terminated = try pgzx.mem.PGCurrentContextAllocator.dupeSentinel(u8, text, 0);
        defer pgzx.mem.PGCurrentContextAllocator.free(terminated);
        return pgzx.err.wrap(pg.pg_strtoint32, .{terminated.ptr});
    }
    pub fn format(value: Value) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(pgzx.mem.PGCurrentContextAllocator, "{d}", .{value}, 0);
    }
};
const Token = sql.Custom(.{ .schema = "a", .name = "token" }, TokenCodec);
const PacketCodec = struct {
    pub const Value = []const u8;
    pub const storage: sql.StorageLayout = .{ .length = null, .alignment = .double };
    pub fn decode(bytes: []const u8) !Value {
        return bytes;
    }
    pub fn encode(value: Value) ![]const u8 {
        return value;
    }
    pub fn parse(text: []const u8) !Value {
        if (text.len % 2 != 0) return error.InvalidCustomText;
        const bytes = try pgzx.mem.PGCurrentContextAllocator.alloc(u8, text.len / 2);
        for (bytes, 0..) |*b, i| {
            b.* = (try nibble(text[2 * i])) * 16 + try nibble(text[2 * i + 1]);
        }
        return bytes;
    }
    fn nibble(ch: u8) !u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            else => error.InvalidCustomText,
        };
    }
    pub fn format(value: Value) ![:0]const u8 {
        const text = try pgzx.mem.PGCurrentContextAllocator.allocSentinel(u8, value.len * 2, 0);
        for (value, 0..) |b, i| {
            text[2 * i] = "0123456789abcdef"[b >> 4];
            text[2 * i + 1] = "0123456789abcdef"[b & 15];
        }
        return text;
    }
};
const Packet = sql.Custom(.{ .schema = "a", .name = "packet" }, PacketCodec);
const Parcel = sql.Composite(.{ .schema = "a", .name = "parcel" }, struct { token: ?Token, packets: ?sql.Array(Packet) });
const Envelope = sql.Composite(.{ .schema = "a", .name = "envelope" }, struct { parcel: ?Parcel });

fn tokenEcho(value: ?Token) ?Token {
    return value;
}
fn packetEcho(value: ?Packet) ?Packet {
    return value;
}
fn tokenValue(value: Token) i32 {
    return value.value;
}
fn packetLength(value: Packet) i32 {
    return @intCast(value.value.len);
}
fn parcelEcho(value: Envelope) Envelope {
    return value;
}
fn uuidEcho(value: CustomUuid) CustomUuid {
    return value;
}
fn packetExpired() !Packet {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT '00ff10a5'::a.packet", .{});
    defer rows.deinit();
    if (!rows.next()) return error.MissingRow;
    const expired = try rows.getBorrowed(Packet, 1);
    _ = rows.next();
    return expired;
}
comptime {
    sql.baseType(Token, "pgzx_token_in", "pgzx_token_out");
    sql.baseType(Packet, "pgzx_packet_in", "pgzx_packet_out");
    sql.function("pgzx_custom_token", tokenEcho);
    sql.function("pgzx_custom_packet", packetEcho);
    sql.function("pgzx_custom_token_value", tokenValue);
    sql.function("pgzx_custom_packet_length", packetLength);
    sql.function("pgzx_custom_envelope", parcelEcho);
    sql.function("pgzx_custom_uuid", uuidEcho);
    sql.function("pgzx_custom_expired", packetExpired);
    sql.function("pgzx_custom_bad_length", badLengthResult);
    sql.function("pgzx_custom_decode_error", rejectedInput);
    sql.function("pgzx_partial_children_errors", testPartialReadAndCopyErrorsReleaseOwnedChildren);
}

fn badLengthResult() sql.Custom(.{ .schema = "pg_catalog", .name = "uuid" }, BytesCodec(.{ .length = 16, .alignment = .char })) {
    return .{ .value = "short" };
}
fn rejectedInput(_: sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, RejectBytes)) void {}

const type_ddl =
    "CREATE SCHEMA a; " ++
    "CREATE TYPE a.token; " ++
    "CREATE FUNCTION a.token_in(cstring) RETURNS a.token AS '$libdir/pgzx_unit','pgzx_token_in' LANGUAGE C STRICT; " ++
    "CREATE FUNCTION a.token_out(a.token) RETURNS cstring AS '$libdir/pgzx_unit','pgzx_token_out' LANGUAGE C STRICT; " ++
    "CREATE TYPE a.token (INPUT=a.token_in, OUTPUT=a.token_out, INTERNALLENGTH=4, ALIGNMENT=int4); " ++
    "CREATE TYPE a.packet; " ++
    "CREATE FUNCTION a.packet_in(cstring) RETURNS a.packet AS '$libdir/pgzx_unit','pgzx_packet_in' LANGUAGE C STRICT; " ++
    "CREATE FUNCTION a.packet_out(a.packet) RETURNS cstring AS '$libdir/pgzx_unit','pgzx_packet_out' LANGUAGE C STRICT; " ++
    "CREATE TYPE a.packet (INPUT=a.packet_in, OUTPUT=a.packet_out, INTERNALLENGTH=variable, ALIGNMENT=double, STORAGE=extended); " ++
    "CREATE TYPE a.parcel AS (token a.token,packets a.packet[]); CREATE TYPE a.envelope AS (parcel a.parcel)";

pub fn testCustomBaseTypeIndependentLiteralsAndRecursiveOwnership() !void {
    const destination = pg.CurrentMemoryContext;
    var owned: Envelope = undefined;
    var promoted: Envelope = undefined;
    var packet_copy: Packet = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec(type_ddl, .{});
        _ = try pgzx.spi.exec("CREATE TABLE a.toasted(v a.packet); ALTER TABLE a.toasted ALTER v SET STORAGE EXTERNAL; INSERT INTO a.toasted VALUES (repeat('00ff10a5',8192)::a.packet)", .{});
        var rows = try s.query("SELECT ROW(ROW('305419896'::a.token,ARRAY[v,NULL,'a10b00ff'::a.packet])::a.parcel)::a.envelope FROM a.toasted UNION ALL SELECT ROW(ROW('-19088743'::a.token,ARRAY['a10b00ff'::a.packet,NULL])::a.parcel)::a.envelope", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        owned = try rows.get(Envelope, 1);
        const view = try rows.getBorrowed(Envelope, 1);
        const packet = view.value.parcel.?.value.packets.?.elements[0].?;
        {
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            promoted = try view.copy();
            packet_copy = try packet.copy();
        }
        try std.testing.expect(packet_copy.value.ptr != packet.value.ptr);
        try std.testing.expect(rows.next());
        const second = try rows.get(Envelope, 1);
        try std.testing.expectEqual(-19088743, second.value.parcel.?.value.token.?.value);
        try std.testing.expectError(error.BorrowedResult, codec.encode(Packet, packet, try codec.resolve(Packet), destination));
        try std.testing.expect(!rows.next());
        var tokens = try s.query("SELECT '305419896'::a.token", .{});
        defer tokens.deinit();
        try std.testing.expect(tokens.next());
        const token = try tokens.get(Token, 1);
        const nd = try codec.encode(Token, token, try codec.resolve(Token), destination);
        try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x78 }, @as([*]const u8, @ptrFromInt(nd.value))[0..4]);
    }
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    defer _ = pgzx.spi.exec("DROP SCHEMA a CASCADE", .{}) catch {};
    inline for (.{ owned, promoted }) |value| {
        const parcel = value.value.parcel.?.value;
        try std.testing.expectEqual(305419896, parcel.token.?.value);
        const packets = parcel.packets.?.elements;
        try std.testing.expect(packets[1] == null);
        try std.testing.expectEqual(32768, packets[0].?.value.len);
        try std.testing.expectEqualSlices(u8, &.{ 0, 255, 16, 165 }, packets[0].?.value[32764..]);
        try std.testing.expectEqualSlices(u8, &.{ 161, 11, 0, 255 }, packets[2].?.value);
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(packets[0].?.value.ptr)));
        var plan = try s.prepare(struct { envelope: Envelope }, "SELECT (($1).parcel).token::text,((($1).parcel).packets)[3]::text");
        defer plan.close() catch {};
        var result = try plan.query(.{ .envelope = value }, .{});
        defer result.deinit();
        try std.testing.expect(result.next());
        try std.testing.expectEqualStrings("305419896", try result.get([]const u8, 1));
        try std.testing.expectEqualStrings("a10b00ff", try result.get([]const u8, 2));
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 16, 165 }, packet_copy.value[0..4]);
}

fn BytesCodec(comptime layout: sql.StorageLayout) type {
    return struct {
        pub const Value = []const u8;
        pub const storage = layout;
        pub fn decode(bytes: []const u8) !Value {
            return bytes;
        }
        pub fn encode(value: Value) ![]const u8 {
            return value;
        }
    };
}
const TextBytes = BytesCodec(.{ .length = null, .alignment = .int });
const CustomText = sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, TextBytes);
const RejectBytes = struct {
    pub const Value = []const u8;
    pub const storage: sql.StorageLayout = .{ .length = null, .alignment = .int };
    pub fn decode(_: []const u8) !Value {
        return error.InvalidCustomLength;
    }
    pub fn encode(value: Value) ![]const u8 {
        return value;
    }
};

// A hook error must not strand destination backing on every failed read/copy.
pub fn testCustomDecodeErrorsReleaseIndependentBacking() !void {
    const RejectText = sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, RejectBytes);
    const payload = try pgzx.mem.PGCurrentContextAllocator.alloc(u8, 65536);
    @memset(payload, 'x');
    const native = try @import("../pgzx/sql/varlena.zig").make(pg.CurrentMemoryContext, payload);
    var destination = try pgzx.mem.createTempAllocSet("custom rejecting decode", .{ .parent = pg.CurrentMemoryContext });
    defer destination.deinit();
    const before = pg.MemoryContextMemAllocated(destination.context(), false);
    for (0..16) |_| {
        try std.testing.expectError(error.InvalidCustomLength, codec.decode(RejectText, .{ .value = @intFromPtr(native), .isnull = false }, pg.TEXTOID, .{ .copy = destination.context() }));
        const old = pg.MemoryContextSwitchTo(destination.context());
        defer _ = pg.MemoryContextSwitchTo(old);
        try std.testing.expectError(error.InvalidCustomLength, (RejectText{ .value = payload }).copy());
    }
    try std.testing.expect(pg.MemoryContextMemAllocated(destination.context(), false) <= before + 65536);
}

const LaterRejectBytes = struct {
    pub const Value = []const u8;
    pub const storage = TextBytes.storage;
    var encodes: usize = 0;
    var decodes: usize = 0;
    pub fn decode(bytes: []const u8) !Value {
        decodes += 1;
        if (std.mem.eql(u8, bytes, "reject")) return error.InvalidCustomLength;
        return bytes;
    }
    pub fn encode(value: Value) ![]const u8 {
        encodes += 1;
        // Allocating encode output is transient, not part of the promoted value.
        return pgzx.mem.PGCurrentContextAllocator.dupe(u8, value);
    }
};
const LaterRejectText = sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, LaterRejectBytes);
const InteriorTextBytes = struct {
    pub const Value = []const u8;
    pub const storage = TextBytes.storage;
    pub fn decode(bytes: []const u8) !Value {
        if (bytes.len == 0) return error.InvalidCustomLength;
        return bytes[1..];
    }
    pub fn encode(value: Value) ![]const u8 {
        const bytes = try pgzx.mem.PGCurrentContextAllocator.alloc(u8, value.len + 1);
        bytes[0] = 'x';
        @memcpy(bytes[1..], value);
        return bytes;
    }
};
const InteriorText = sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, InteriorTextBytes);
const PartialChildren = sql.Composite(.{ .schema = "a", .name = "partial_children" }, struct {
    text: []const u8,
    name: sql.Name,
    bytes: sql.Bytea,
    json: sql.Jsonb,
    number: sql.Numeric,
    texts: sql.Array([]const u8),
    custom: InteriorText,
    last: LaterRejectText,
});

// A later Zig error must release earlier, recursively owned fields/elements,
// without freeing source views or moving successful results to a child context.
pub fn testPartialReadAndCopyErrorsReleaseOwnedChildren() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA a; CREATE TYPE a.partial_children AS (text text,name name,bytes bytea,json jsonb,number numeric,texts text[],custom text,last text)", .{});
    defer _ = pgzx.spi.exec("DROP SCHEMA a CASCADE", .{}) catch {};
    var bounded = true;
    inline for (.{ "array", "composite", "nested" }) |shape| {
        inline for (.{ false, true }) |copy| {
            var destination = try pgzx.mem.createTempAllocSet("partial children destination", .{ .parent = pg.CurrentMemoryContext });
            defer destination.deinit();
            const s = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            var rows = try s.query(
                "WITH input AS (SELECT repeat('x',65536) t), fixtures AS (SELECT t," ++
                    "ROW(t,'kept',t::bytea,'{}'::jsonb,1.25,ARRAY[t,NULL],t,t)::a.partial_children g," ++
                    "ROW(t,'kept',t::bytea,'{}'::jsonb,1.25,ARRAY[t,NULL],t,'reject')::a.partial_children b FROM input) " ++
                    "SELECT g,b,ARRAY[t,NULL,'reject'],ARRAY[g,NULL,b] FROM fixtures",
                .{},
            );
            defer rows.deinit();
            try std.testing.expect(rows.next());
            const source = try rows.getBorrowed(PartialChildren, 1);
            var rejected = source;
            rejected.value.last.value = "reject";
            const flat = try sql.Array(LaterRejectText).init(&.{3}, &.{-1}, &.{ source.value.last, null, .{ .value = "reject" } });
            const nested = try sql.Array(PartialChildren).init(&.{3}, &.{-1}, &.{ source, null, rejected });
            const survivor = if (copy) survivor: {
                const old = pg.MemoryContextSwitchTo(destination.context());
                defer _ = pg.MemoryContextSwitchTo(old);
                break :survivor try source.copy();
            } else try rows.get(PartialChildren, 1);
            const before = pg.MemoryContextMemAllocated(destination.context(), true);
            LaterRejectBytes.encodes = 0;
            LaterRejectBytes.decodes = 0;
            for (0..16) |_| {
                if (copy) {
                    const old = pg.MemoryContextSwitchTo(destination.context());
                    defer _ = pg.MemoryContextSwitchTo(old);
                    if (comptime std.mem.eql(u8, shape, "array")) {
                        try std.testing.expectError(error.InvalidCustomLength, flat.copy());
                    } else if (comptime std.mem.eql(u8, shape, "composite")) {
                        try std.testing.expectError(error.InvalidCustomLength, rejected.copy());
                    } else {
                        try std.testing.expectError(error.InvalidCustomLength, nested.copy());
                    }
                } else {
                    if (comptime std.mem.eql(u8, shape, "array")) {
                        try std.testing.expectError(error.InvalidCustomLength, rows.get(sql.Array(LaterRejectText), 3));
                    } else if (comptime std.mem.eql(u8, shape, "composite")) {
                        try std.testing.expectError(error.InvalidCustomLength, rows.get(PartialChildren, 2));
                    } else {
                        try std.testing.expectError(error.InvalidCustomLength, rows.get(sql.Array(PartialChildren), 4));
                    }
                }
            }
            const after = pg.MemoryContextMemAllocated(destination.context(), true);
            pgzx.elog.Info(@src(), "partial children {s} {s}: before={d} after={d} limit={d}", .{ shape, if (copy) "copy" else "read", before, after, before + 65536 });
            bounded = bounded and after <= before + 65536;
            const calls: usize = if (comptime std.mem.eql(u8, shape, "composite")) 16 else 32;
            try std.testing.expectEqual(calls, LaterRejectBytes.decodes);
            try std.testing.expectEqual(if (copy) calls else 0, LaterRejectBytes.encodes);
            inline for (.{ source, survivor }) |value| {
                try std.testing.expectEqual(65536, value.value.text.len);
                try std.testing.expectEqual(@as(u8, 'x'), value.value.text[65535]);
                try std.testing.expectEqual(@as(u8, 'x'), value.value.bytes.bytes()[65535]);
                try std.testing.expectEqual(@as(u8, 'x'), value.value.custom.value[65534]);
                try std.testing.expectEqual(@as(u8, 'x'), value.value.last.value[65535]);
                try std.testing.expectEqual(@as(u8, 'x'), value.value.texts.elements[0].?[65535]);
            }
            inline for (.{ survivor.value.text.ptr, survivor.value.name.value.ptr, survivor.value.bytes.ptr, survivor.value.json.ptr, survivor.value.number.ptr, survivor.value.texts.dimensions.ptr, survivor.value.texts.lower_bounds.ptr, survivor.value.texts.elements.ptr, survivor.value.texts.elements[0].?.ptr, survivor.value.custom.value.ptr - 1, survivor.value.last.value.ptr }) |ptr|
                try std.testing.expectEqual(destination.context(), pg.GetMemoryChunkContext(@constCast(ptr)));
        }
    }
    try std.testing.expect(bounded);
}

pub fn testCustomDecoderRevalidatesCompositeFields() !void {
    @import("fmgr.zig").requireDisposable() catch return error.SkipZigTest;
    const Decoder = struct {
        pub const Value = bool;
        pub const storage: sql.StorageLayout = .{ .length = null, .alignment = .int };
        pub fn decode(bytes: []const u8) !bool {
            _ = try pgzx.spi.connect();
            defer pgzx.spi.finish();
            _ = try pgzx.spi.exec("ALTER TYPE a.flag RENAME TO old_flag; CREATE TYPE a.flag AS ENUM ('other')", .{});
            // Make the live descriptor valid again without changing a.input's OID.
            if (std.mem.eql(u8, bytes, "rebind"))
                _ = try pgzx.spi.exec("ALTER TYPE a.input ALTER ATTRIBUTE e TYPE a.flag", .{});
            return true;
        }
        pub fn encode(_: bool) ![]const u8 {
            return "x";
        }
    };
    const Bytes = sql.Custom(.{ .schema = "pg_catalog", .name = "bytea" }, Decoder);
    const Flag = sql.Enum(.{ .schema = "a", .name = "flag" }, enum { ok });
    const Input = sql.Composite(.{ .schema = "a", .name = "input" }, struct { b: Bytes, e: ?Flag });
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    for ([_][:0]const u8{
        "SELECT ROW('x','ok')::a.input",
        "SELECT ROW('x',NULL)::a.input",
        // No enum payload to decode: only the captured field OID detects the change.
        "SELECT ROW('rebind',NULL)::a.input",
    }) |statement| {
        _ = try pgzx.spi.exec("CREATE SCHEMA a; CREATE TYPE a.flag AS ENUM ('ok'); CREATE TYPE a.input AS (b bytea,e a.flag)", .{});
        defer _ = pgzx.spi.exec("DROP SCHEMA a CASCADE", .{}) catch {};
        var rows = try s.query(statement, .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expectError(error.SqlTypeMismatch, rows.get(Input, 1));
    }
}

pub fn testCustomUnalignedPackedVarlenaAndDecodeContext() !void {
    const varatt = @import("../pgzx/varatt.zig");
    var packed_bytes: [8]u8 align(4) = undefined;
    varatt.SET_VARSIZE_1B(&packed_bytes[1], 6);
    @memcpy(packed_bytes[2..7], "x7!q9");
    const nd = pg.NullableDatum{ .value = @intFromPtr(&packed_bytes[1]), .isnull = false };
    const argument = try codec.decode(CustomText, nd, pg.TEXTOID, .argument);
    try std.testing.expectEqualStrings("x7!q9", argument.value);
    try std.testing.expect(argument.origin == .argument);
    const owned = try codec.decode(CustomText, nd, pg.TEXTOID, .{ .copy = pg.CurrentMemoryContext });
    const AllocatingCodec = struct {
        pub const Value = []const u8;
        pub const storage = TextBytes.storage;
        pub fn decode(bytes: []const u8) !Value {
            return pgzx.mem.PGCurrentContextAllocator.dupe(u8, bytes);
        }
        pub fn encode(value: Value) ![]const u8 {
            return value;
        }
    };
    const AllocatingText = sql.Custom(.{ .schema = "pg_catalog", .name = "text" }, AllocatingCodec);
    var destination = try pgzx.mem.createAllocSetContext("custom decoder destination", .{ .parent = pg.CurrentMemoryContext });
    defer destination.deinit();
    const allocated = try codec.decode(AllocatingText, nd, pg.TEXTOID, .{ .copy = destination.context() });
    try std.testing.expectEqual(destination.context(), pg.GetMemoryChunkContext(@constCast(allocated.value.ptr)));
    @memset(&packed_bytes, 0);
    try std.testing.expectEqualStrings("x7!q9", owned.value);
    try std.testing.expectEqual(pg.CurrentMemoryContext, owned.origin.context);
}

pub fn testCustomRejectsLayoutBeforeNullOrDatumAccess() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE SCHEMA a; CREATE DOMAIN a.uuid_domain AS uuid; CREATE TYPE a.shell", .{});
    defer _ = pgzx.spi.exec("DROP SCHEMA a CASCADE", .{}) catch {};
    inline for (.{
        .{ "pg_catalog", "uuid", @as(?u16, 15), .char },
        .{ "pg_catalog", "uuid", @as(?u16, 16), .int },
        .{ "pg_catalog", "int4", @as(?u16, 4), .int },
        .{ "pg_catalog", "uuid", @as(?u16, 0), .char },
        .{ "pg_catalog", "uuid", @as(?u16, 32768), .char },
        .{ "pg_catalog", "text", @as(?u16, null), .char },
        .{ "pg_catalog", "text", @as(?u16, null), .short },
        .{ "a", "uuid_domain", @as(?u16, 16), .char },
        .{ "a", "shell", @as(?u16, 4), .int },
    }) |e| {
        const Bad = sql.Custom(.{ .schema = e[0], .name = e[1] }, BytesCodec(.{ .length = e[2], .alignment = e[3] }));
        try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(Bad));
        try std.testing.expectError(error.SqlTypeMismatch, codec.resolve(sql.Array(Bad)));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?Bad, .{ .value = 1, .isnull = true }, pg.UUIDOID, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(Bad, .{ .value = 1, .isnull = false }, pg.UUIDOID, .argument));
        try std.testing.expectError(error.SqlTypeMismatch, codec.encode(?Bad, null, pg.UUIDOID, pg.CurrentMemoryContext));
    }
    try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?CustomUuid, .{ .value = 1, .isnull = true }, pg.TEXTOID, .argument));
    const BadLength = sql.Custom(.{ .schema = "pg_catalog", .name = "uuid" }, BytesCodec(.{ .length = 16, .alignment = .char }));
    try std.testing.expectError(error.InvalidCustomLength, codec.encode(BadLength, .{ .value = "too short" }, pg.UUIDOID, pg.CurrentMemoryContext));
    try std.testing.expectError(error.InvalidCustomLength, (BadLength{ .value = "too short" }).copy());
    const oversized: []const u8 = @as([*]const u8, @ptrFromInt(1))[0..pg.MaxAllocSize];
    try std.testing.expectError(error.SqlValueTooLarge, codec.encode(CustomText, .{ .value = oversized }, pg.TEXTOID, pg.CurrentMemoryContext));
    const expired = CustomText{ .value = oversized, .origin = .borrowed };
    try std.testing.expectError(error.BorrowedResult, codec.encode(CustomText, expired, pg.TEXTOID, pg.CurrentMemoryContext));
}

// A decode returning a native varlena slice must retain copied backing bytes,
// not a detoast temporary or the SPI row context.
pub fn testCustomNativeVarlenaOwnedReadsAndIndependentCopies() !void {
    const destination = pg.CurrentMemoryContext;
    var owned: CustomText = undefined;
    var promoted: CustomText = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        _ = try pgzx.spi.exec("CREATE TEMP TABLE custom_native(v text); ALTER TABLE custom_native ALTER v SET STORAGE EXTERNAL; INSERT INTO custom_native VALUES (repeat('q7',32768)),('packed!')", .{});
        var rows = try s.query("SELECT v FROM custom_native ORDER BY length(v) DESC", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        owned = try rows.get(CustomText, 1);
        const view = try rows.getBorrowed(CustomText, 1);
        {
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            promoted = try view.copy();
        }
        try std.testing.expect(promoted.value.ptr != view.value.ptr);
        try std.testing.expect(rows.next());
        try std.testing.expectEqualStrings("packed!", (try rows.get(CustomText, 1)).value);
        try std.testing.expectError(error.BorrowedResult, codec.encode(CustomText, view, pg.TEXTOID, destination));
        try std.testing.expect(!rows.next());
        _ = try pgzx.spi.exec("DROP TABLE custom_native", .{});
    }
    inline for (.{ owned, promoted }) |value| {
        try std.testing.expectEqual(65536, value.value.len);
        try std.testing.expectEqualStrings("q7q7q7q7", value.value[65528..]);
        try std.testing.expectEqual(destination, pg.GetMemoryChunkContext(@constCast(value.value.ptr)));
        const copy = try value.copy();
        try std.testing.expect(copy.value.ptr != value.value.ptr);
    }
}

// A raw UUID byte contract must not be interpreted through native input/output.
pub fn testCustomExistingUuidByteContract() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT '01234567-89ab-cdef-1032-547698badcfe'::uuid", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const value = try rows.get(CustomUuid, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe }, &value.value);
    var plan = try s.prepare(struct { uuid: CustomUuid }, "SELECT $1::text");
    defer plan.close() catch {};
    var output = try plan.query(.{ .uuid = value }, .{});
    defer output.deinit();
    try std.testing.expect(output.next());
    try std.testing.expectEqualStrings("01234567-89ab-cdef-1032-547698badcfe", try output.get([]const u8, 1));
}
