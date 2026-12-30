const std = @import("std");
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

pub fn required(value: LegacyResult) LegacyResult {
    return value;
}

// Only the postmaster's environment can opt in to invasive regressions.
fn isDisposable() bool {
    const value = pg.getenv("PGZX_TEST_DISPOSABLE");
    return value != null and std.mem.eql(u8, std.mem.span(value), "1");
}

pub fn requireDisposable() !void {
    if (!isDisposable()) return error.DisposableClusterRequired;
}

comptime {
    pgzx.sql.function("pgzx_test_disposable", isDisposable);
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_optional_legacy", optionalLegacy);
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_probe_in", probeIn);
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_probe_out", probeOut);
}

fn probeIn(_: pg.FunctionCallInfo) pg.Datum {
    return 42;
}

fn probeOut(value: pg.Datum) ![]const u8 {
    if (value != 42) return error.UnexpectedProbeValue;
    // The declared cstring result must select sliceToDatumCString even without a call expression.
    return "42";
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
