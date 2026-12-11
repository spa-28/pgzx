const pgzx = @import("../pgzx.zig");

const pg = pgzx.pg;

pub fn mixed(fcinfo: pg.FunctionCallInfo, value: i32, enabled: bool, label: ?[:0]const u8) !?[:0]const u8 {
    if (fcinfo.*.nargs != 3) return error.UnexpectedArgumentCount;
    if (!enabled) return null;
    return try pgzx.str.format("{d}:{s}", .{ value, label orelse "<null>" });
}

// The SQL regression also exercises a converter without OID-aware methods.
const LegacyResult = struct {
    pub const Type = @This();

    value: i32,

    pub fn fromNullableDatum(d: pg.NullableDatum) !Type {
        return .{ .value = try pgzx.datum.fromNullableDatum(i32, d) };
    }

    pub fn toNullableDatum(self: Type) !pg.NullableDatum {
        return pgzx.datum.toNullableDatum(self.value);
    }
};

pub fn required(value: i32) LegacyResult {
    return .{ .value = value };
}

comptime {
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_optional_legacy", optionalLegacy);
}

fn optionalLegacy(value: ?LegacyResult) ?LegacyResult {
    return value;
}

pub fn charRoundTrip(value: ?[:0]const u8) ?[:0]const u8 {
    return value;
}

pub fn nameRoundTrip(value: [:0]const u8) [:0]const u8 {
    return value;
}
