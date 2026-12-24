const std = @import("std");
const pg = @import("pgzx_pgsys");
const err = @import("../err.zig");
const elog = @import("../elog.zig");
const mem = @import("../mem.zig");
const varlena = @import("varlena.zig");
const Origin = @import("bytea.zig").Bytea.Origin;

pub const Jsonb = Reference(pg.JSONBOID);
pub const Numeric = Reference(pg.NUMERICOID);

/// Days since 2000-01-01, or PostgreSQL's date infinity sentinels.
pub const Date = Temporal(pg.DateADT, pg.DATEOID);
/// Microseconds since midnight, including 24:00:00 (no infinity).
pub const Time = Temporal(pg.TimeADT, pg.TIMEOID);
/// Microseconds since 2000-01-01 without time zone, or timestamp infinities.
pub const Timestamp = Temporal(pg.Timestamp, pg.TIMESTAMPOID);
/// Microseconds since 2000-01-01 UTC, or timestamp infinities.
pub const TimestampTz = Temporal(pg.TimestampTz, pg.TIMESTAMPTZOID);

/// PostgreSQL interval components without normalization.
pub const Interval = struct {
    months: i32,
    days: i32,
    microseconds: i64,

    const Self = @This();

    pub fn parse(text: []const u8) !Self {
        const datum = try input(pg.INTERVALOID, text);
        defer pg.pfree(@ptrFromInt(datum));
        return fromDatum(datum);
    }

    /// The returned text belongs to CurrentMemoryContext.
    pub fn toText(self: Self) ![]const u8 {
        const datum = try self.toDatum();
        defer pg.pfree(@ptrFromInt(datum));
        return output(pg.INTERVALOID, datum);
    }

    pub fn fromDatum(value: pg.Datum) !Self {
        if (value == 0) return error.SqlTypeMismatch;
        const native: *const pg.Interval = @ptrFromInt(value);
        return .{ .months = native.month, .days = native.day, .microseconds = native.time };
    }

    pub fn toDatum(self: Self) !pg.Datum {
        const native = try mem.PGCurrentContextAllocator.create(pg.Interval);
        native.* = .{ .month = self.months, .day = self.days, .time = self.microseconds };
        return @intFromPtr(native);
    }
};

pub const Address = union(enum) {
    v4: [4]u8,
    v6: [16]u8,
};

pub const Inet = Network(pg.INETOID);
pub const Cidr = Network(pg.CIDROID);

/// Native, ordinarily detoasted storage. Borrowed values expire with their row;
/// call copy() while live in the desired destination context to retain them.
/// Like Bytea, context markers do not detect expired pointers.
fn Reference(comptime oid: pg.Oid) type {
    return struct {
        ptr: *const pg.struct_varlena,
        origin: Origin,

        const Self = @This();

        pub fn parse(text: []const u8) !Self {
            return .{ .ptr = @ptrFromInt(try input(oid, text)), .origin = .{ .context = pg.CurrentMemoryContext } };
        }

        /// The returned text belongs to CurrentMemoryContext.
        pub fn toText(self: Self) ![]const u8 {
            return output(oid, @intFromPtr(self.ptr));
        }

        /// Always makes an independent, aligned copy in CurrentMemoryContext.
        pub fn copy(self: Self) !Self {
            const flat = try err.wrap(pg.pg_detoast_datum_copy, .{@constCast(self.ptr)});
            return .{ .ptr = @ptrCast(flat), .origin = .{ .context = pg.CurrentMemoryContext } };
        }
    };
}

fn Temporal(comptime Native: type, comptime oid: pg.Oid) type {
    return struct {
        value: Native,

        const Self = @This();

        pub fn parse(text: []const u8) !Self {
            return fromDatum(try input(oid, text));
        }

        /// Uses the server's DateStyle and (for TimestampTz) TimeZone settings.
        /// The returned text belongs to CurrentMemoryContext.
        pub fn toText(self: Self) ![]const u8 {
            return output(oid, try self.toDatum());
        }

        pub fn fromDatum(value: pg.Datum) !Self {
            const native = if (oid == pg.DATEOID) pg.DatumGetDateADT(value) else pg.DatumGetInt64(value);
            try err.wrap(check, .{native});
            return .{ .value = native };
        }

        pub fn toDatum(self: Self) !pg.Datum {
            try err.wrap(check, .{self.value});
            return if (oid == pg.DATEOID) pg.DateADTGetDatum(self.value) else pg.Int64GetDatum(self.value);
        }

        // The same limits as PostgreSQL's date/time binary receive functions.
        fn check(value: Native) void {
            const valid = if (oid == pg.DATEOID)
                value == pg.DATEVAL_NOBEGIN or value == pg.DATEVAL_NOEND or
                    (value >= pg.DATETIME_MIN_JULIAN - pg.POSTGRES_EPOCH_JDATE and value < pg.DATE_END_JULIAN - pg.POSTGRES_EPOCH_JDATE)
            else if (oid == pg.TIMEOID)
                value >= 0 and value <= pg.USECS_PER_DAY
            else
                value == pg.DT_NOBEGIN or value == pg.DT_NOEND or
                    (value >= pg.MIN_TIMESTAMP and value < pg.END_TIMESTAMP);
            if (!valid) {
                elog.ereport(@src(), .Error, .{
                    elog.errcode(pg.ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
                    elog.errmsg("SQL date/time value out of range", .{}),
                });
                unreachable;
            }
        }
    };
}

fn Network(comptime oid: pg.Oid) type {
    return struct {
        address: Address,
        prefix: u8,

        const Self = @This();

        pub fn parse(text: []const u8) !Self {
            const datum = try input(oid, text);
            defer pg.pfree(@ptrFromInt(datum));
            return fromDatum(datum);
        }

        /// The returned text belongs to CurrentMemoryContext.
        pub fn toText(self: Self) ![]const u8 {
            const datum = try self.toDatum();
            defer pg.pfree(@ptrFromInt(datum));
            return output(oid, datum);
        }

        pub fn fromDatum(value: pg.Datum) !Self {
            if (value == 0) return error.SqlTypeMismatch;
            const original: [*c]pg.struct_varlena = @ptrFromInt(value);
            const flat = try err.wrap(pg.pg_detoast_datum_packed, .{original});
            if (flat == null) return error.SqlTypeMismatch;
            defer if (@intFromPtr(flat) != value) pg.pfree(flat);
            var family: u8 = undefined;
            var prefix: u8 = undefined;
            var address: [16]u8 = undefined;
            if (!pg.pgzx_network_decode(@ptrCast(flat), &family, &prefix, address[0..].ptr))
                return error.InvalidNetworkAddress;
            return .{
                .address = switch (family) {
                    4 => .{ .v4 = address[0..4].* },
                    6 => .{ .v6 = address },
                    else => return error.InvalidNetworkAddress,
                },
                .prefix = prefix,
            };
        }

        pub fn toDatum(self: Self) !pg.Datum {
            var address: [16]u8 = undefined;
            const length: usize = switch (self.address) {
                .v4 => |raw| blk: {
                    @memcpy(address[0..4], raw[0..]);
                    @memset(address[4..], 0);
                    break :blk 4;
                },
                .v6 => |raw| blk: {
                    @memcpy(address[0..], raw[0..]);
                    break :blk 16;
                },
            };
            if (!validNetwork(address[0..length], self.prefix)) return error.InvalidNetworkAddress;
            const family: u8 = if (length == 4) 4 else 6;
            const native = try err.wrap(pg.pgzx_network_encode, .{ family, self.prefix, address[0..].ptr });
            return @intFromPtr(native orelse return error.InvalidNetworkAddress);
        }

        fn validNetwork(bytes: []const u8, prefix: u8) bool {
            if (prefix > bytes.len * 8) return false;
            return oid != pg.CIDROID or !hasHostBits(bytes, prefix);
        }
    };
}

fn hasHostBits(address: []const u8, prefix: u8) bool {
    const full_bytes: usize = prefix / 8;
    const partial_bits = prefix % 8;
    if (partial_bits != 0 and address[full_bytes] & (@as(u8, 0xff) >> @intCast(partial_bits)) != 0)
        return true;
    const first_host = full_bytes + @as(usize, @intFromBool(partial_bits != 0));
    for (address[first_host..]) |byte| {
        if (byte != 0) return true;
    }
    return false;
}

/// Validate before inspecting bytes or narrowing their length for PostgreSQL.
/// Shared by the text codec and native type input.
pub fn validateText(bytes: []const u8) !void {
    _ = try varlena.checkedSize(bytes.len);
    if (std.mem.findScalar(u8, bytes, 0) != null) return error.InvalidSqlText;
    if (bytes.len != 0 and !try err.wrap(pg.pg_verify_mbstr, .{ pg.GetDatabaseEncoding(), bytes.ptr, @as(c_int, @intCast(bytes.len)), true }))
        return error.InvalidSqlText;
}

fn input(oid: pg.Oid, text: []const u8) !pg.Datum {
    try validateText(text);
    const terminated = try mem.PGCurrentContextAllocator.dupeSentinel(u8, text, 0);
    defer mem.PGCurrentContextAllocator.free(terminated);
    var function: pg.Oid = undefined;
    var parameter: pg.Oid = undefined;
    try err.wrap(pg.getTypeInputInfo, .{ oid, &function, &parameter });
    return err.wrap(pg.OidInputFunctionCall, .{ function, terminated.ptr, parameter, @as(i32, -1) });
}

fn output(oid: pg.Oid, value: pg.Datum) ![]const u8 {
    var function: pg.Oid = undefined;
    var is_varlena: bool = undefined;
    try err.wrap(pg.getTypeOutputInfo, .{ oid, &function, &is_varlena });
    const text = try err.wrap(pg.OidOutputFunctionCall, .{ function, value });
    return std.mem.span(text);
}
