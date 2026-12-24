const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const sql = pgzx.sql;
const codec = @import("../pgzx/sql/codec.zig");
const varatt = @import("../pgzx/varatt.zig");
const varlena = @import("../pgzx/sql/varlena.zig");

pub fn testNativeIntervalPartsAndText() !void {
    _ = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("SET LOCAL IntervalStyle TO postgres", .{});

    const x = try sql.Interval.parse("1 year 2 mons -3 days 00:00:00.000007");
    try std.testing.expectEqual(@as(i32, 14), x.months);
    try std.testing.expectEqual(@as(i32, -3), x.days);
    try std.testing.expectEqual(@as(i64, 7), x.microseconds);
    try std.testing.expectEqualStrings("1 year 2 mons -3 days +00:00:00.000007", try x.toText());

    if (pg.PG_VERSION_NUM >= 170000) {
        inline for (.{ "-infinity", "infinity" }) |text|
            try std.testing.expectEqualStrings(text, try (try sql.Interval.parse(text)).toText());
    } else {
        const finite = try sql.Interval.parse("3 mons 2 days 04:05:06.000007");
        try std.testing.expectEqual(@as(i32, 3), finite.months);
        try std.testing.expectEqual(@as(i32, 2), finite.days);
        try std.testing.expectEqual(@as(i64, 14_706_000_007), finite.microseconds);
    }
}

pub fn testNativeNetworkPartsAndText() !void {
    const host = try sql.Inet.parse("192.0.2.129/25");
    switch (host.address) {
        .v4 => |address| try std.testing.expectEqual(@as(u8, 129), address[3]),
        .v6 => unreachable,
    }
    try std.testing.expectEqual(@as(u8, 25), host.prefix);
    try std.testing.expectEqualStrings("2001:db8::/64", try (try sql.Cidr.parse("2001:db8::/64")).toText());

    const zero = try sql.Inet.parse("0.0.0.0/0");
    switch (zero.address) {
        .v4 => |address| try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &address),
        .v6 => unreachable,
    }
    try std.testing.expectEqual(@as(u8, 0), zero.prefix);
    try std.testing.expectEqual(@as(u8, 32), (try sql.Inet.parse("192.0.2.129/32")).prefix);
    try std.testing.expectEqual(@as(u8, 128), (try sql.Inet.parse("2001:db8::1/128")).prefix);
}

pub fn testNativeNetworkTableShortVarlenaAndGuards() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    _ = try pgzx.spi.exec("CREATE TEMP TABLE pgzx_native_network(i inet, c cidr) ON COMMIT DROP; INSERT INTO pgzx_native_network VALUES ('192.0.2.129/25', '2001:db8::/64')", .{});
    var rows = try s.query("SELECT i,c FROM pgzx_native_network", .{});
    defer rows.deinit();
    try std.testing.expect(rows.next());
    const inet = try rows.get(sql.Inet, 1);
    const cidr = try rows.get(sql.Cidr, 2);
    try std.testing.expectEqual(@as(u8, 25), inet.prefix);
    try std.testing.expectEqual(@as(u8, 64), cidr.prefix);

    const datum = try inet.toDatum();
    defer pg.pfree(@ptrFromInt(datum));
    const payload = varlena.payload(@ptrFromInt(datum));
    var short_network: [129]u8 align(4) = undefined;
    try std.testing.expect(payload.len + 1 <= 127);
    varatt.SET_VARSIZE_1B(&short_network[1], payload.len + 1);
    @memcpy(short_network[2 .. 2 + payload.len], payload);
    const decoded = try codec.decode(sql.Inet, .{ .value = @intFromPtr(&short_network[1]), .isnull = false }, pg.INETOID, .argument);
    try std.testing.expectEqual(@as(u8, 25), decoded.prefix);

    const absent = pg.NullableDatum{ .value = 0, .isnull = true };
    inline for (.{ sql.Interval, sql.Inet, sql.Cidr }) |T| {
        const descriptor = sql.describe(T).?;
        try std.testing.expectError(error.SqlTypeMismatch, codec.decode(?T, absent, pg.TEXTOID, .argument));
        try std.testing.expect((try codec.decode(?T, absent, descriptor.oid, .argument)) == null);
    }

    const bad_prefix = sql.Inet{ .address = .{ .v4 = .{ 192, 0, 2, 1 } }, .prefix = 33 };
    try std.testing.expectError(error.InvalidNetworkAddress, bad_prefix.toDatum());
    const host_bits = sql.Cidr{ .address = .{ .v4 = .{ 192, 0, 2, 129 } }, .prefix = 25 };
    try std.testing.expectError(error.InvalidNetworkAddress, host_bits.toDatum());
}

pub fn testNativeIndirectNetworkDatums() !void {
    const inet = try decodeIndirectNetwork(sql.Inet, .{
        .address = .{ .v4 = .{ 192, 0, 2, 129 } },
        .prefix = 25,
    });
    const cidr = try decodeIndirectNetwork(sql.Cidr, .{
        .address = .{ .v6 = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
        .prefix = 64,
    });
    try std.testing.expectEqual(@as(u8, 25), inet.prefix);
    try std.testing.expectEqual(@as(u8, 64), cidr.prefix);
}

fn decodeIndirectNetwork(comptime T: type, value: T) !T {
    const datum = try value.toDatum();
    defer pg.pfree(@ptrFromInt(datum));
    var external: [varatt.VARHDRSZ_EXTERNAL + @sizeOf(varatt.varatt_indirect)]u8 align(@alignOf(varatt.varattrib_1b_e)) = undefined;
    @memset(&external, 0);
    varatt.SET_VARTAG_EXTERNAL(&external, varatt.VARTAG_INDIRECT);
    var reference: varatt.varatt_indirect = .{ .pointer = @ptrFromInt(datum) };
    @memcpy(external[varatt.VARHDRSZ_EXTERNAL..], std.mem.asBytes(&reference));
    return codec.decode(T, .{ .value = @intFromPtr(&external), .isnull = false }, sql.describe(T).?.oid, .argument);
}

pub fn testNativePreparedArraysSurviveFinish() !void {
    const Intervals = sql.Array(sql.Interval);
    const Inets = sql.Array(sql.Inet);
    const Cidrs = sql.Array(sql.Cidr);
    const interval = try sql.Interval.parse("1 year 2 mons -3 days 00:00:00.000007");
    const inet = try sql.Inet.parse("192.0.2.129/25");
    const cidr = try sql.Cidr.parse("2001:db8::/64");
    const interval_array = try Intervals.init(&.{3}, &.{-2}, &.{ interval, null, interval });
    const inet_array = try Inets.init(&.{3}, &.{-2}, &.{ inet, null, inet });
    const cidr_array = try Cidrs.init(&.{3}, &.{-2}, &.{ cidr, null, cidr });
    const Params = struct { intervals: Intervals, inets: Inets, cidrs: Cidrs };
    const Retained = struct { intervals: Intervals, inets: Inets, cidrs: Cidrs };
    var retained: Retained = undefined;
    {
        const s = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        var plan = try s.prepare(Params, "SELECT $1,$2,$3");
        defer plan.close() catch {};
        var rows = try plan.query(.{ .intervals = interval_array, .inets = inet_array, .cidrs = cidr_array }, .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        retained = .{
            .intervals = try rows.get(Intervals, 1),
            .inets = try rows.get(Inets, 2),
            .cidrs = try rows.get(Cidrs, 3),
        };
        try std.testing.expect(retained.intervals.elements[1] == null);
        try std.testing.expect(retained.inets.elements[1] == null);
        try std.testing.expect(retained.cidrs.elements[1] == null);
        try std.testing.expectEqualSlices(i32, &.{-2}, retained.intervals.lower_bounds);
        try std.testing.expect(!rows.next());
    }
    try std.testing.expectEqual(@as(i32, 14), retained.intervals.elements[0].?.months);
    try std.testing.expectEqual(@as(u8, 25), retained.inets.elements[0].?.prefix);
    try std.testing.expectEqualStrings("2001:db8::/64", try retained.cidrs.elements[0].?.toText());
}

fn intervalIdentity(value: ?sql.Interval) ?sql.Interval {
    return value;
}

fn inetIdentity(value: ?sql.Inet) ?sql.Inet {
    return value;
}

fn cidrIdentity(value: ?sql.Cidr) ?sql.Cidr {
    return value;
}

fn parseInterval(text: []const u8) !sql.Interval {
    return sql.Interval.parse(text);
}

fn parseInet(text: []const u8) !sql.Inet {
    return sql.Inet.parse(text);
}

fn parseCidr(text: []const u8) !sql.Cidr {
    return sql.Cidr.parse(text);
}

comptime {
    sql.function("pgzx_native_echo_interval", intervalIdentity);
    sql.function("pgzx_native_echo_inet", inetIdentity);
    sql.function("pgzx_native_echo_cidr", cidrIdentity);
    sql.function("pgzx_native_parse_interval", parseInterval);
    sql.function("pgzx_native_parse_inet", parseInet);
    sql.function("pgzx_native_parse_cidr", parseCidr);
}
