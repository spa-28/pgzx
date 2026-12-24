const std = @import("std");
const z = @import("pgzx");
const sql = z.sql;
const ddl = sql.ddl;
const config = @import("fixture");
fn backend() void {
    if (config.poison) @compileError("generator analyzed callback or codec body");
}
const Mood = sql.Enum(.{ .extension = config.name, .name = "mood" }, enum { sad, ok, @"it's\\ok" });
const Row = sql.Composite(.{ .extension = config.name, .name = "fix5_row" }, struct { mood: Mood, moods: sql.Array(Mood), builtin_text: []const u8, builtin_uuid: sql.Uuid });
const Nested = sql.Composite(.{ .extension = config.name, .name = "nested" }, struct { row: Row, token: Token });
const Codec = struct {
    pub const Value = i32;
    pub const storage: sql.StorageLayout = .{ .length = 4, .alignment = .int };
    pub fn parse(text: []const u8) !Value {
        backend();
        return std.fmt.parseInt(i32, text, 10);
    }
    pub fn format(value: Value) ![:0]const u8 {
        backend();
        return std.fmt.allocPrintSentinel(z.mem.PGCurrentContextAllocator, "{d}", .{value}, 0);
    }
    pub fn encode(value: Value) ![]const u8 {
        backend();
        const bits: u32 = @bitCast(value);
        return z.mem.PGCurrentContextAllocator.dupe(u8, &.{ @truncate(bits >> 24), @truncate(bits >> 16), @truncate(bits >> 8), @truncate(bits) });
    }
    pub fn decode(bytes: []const u8) !Value {
        backend();
        var bits: u32 = 0;
        for (bytes) |b| bits = (bits << 8) | b;
        return @bitCast(bits);
    }
};
const Token = sql.Custom(.{ .extension = config.name, .name = "token" }, Codec);
fn echo(value: Mood) Mood {
    backend();
    return value;
}
fn integer(value: i32) i32 {
    backend();
    return value;
}
fn array(value: sql.Array(Mood)) sql.Array(Mood) {
    backend();
    return value;
}
fn nested(value: Nested) Nested {
    backend();
    return value;
}
fn mismatch(state: i64, value: i32) i64 {
    backend();
    return state + value;
}
fn empty(state: i64) i64 {
    backend();
    return state + 1;
}
fn match(state: i64, value: i64) i64 {
    backend();
    return state + value;
}
fn final(state: ?i64) ?i64 {
    backend();
    return state;
}
fn series(out: *sql.SetOf(i32), n: i32) !void {
    backend();
    var i: i32 = 0;
    while (i < n) : (i += 1) try out.put(i);
}
const builtin = @import("builtin");
const ModeScalar = if (builtin.mode == .debug and builtin.link_libc and !builtin.strip_debug_info) i32 else i64;
const ArchScalar = if (builtin.position_independent_code and (builtin.cpu.arch == .aarch64 or
    (builtin.cpu.arch == .x86_64 and std.mem.eql(u8, builtin.cpu.model.name, "x86_64")))) i16 else i64;
fn modeEcho(value: ModeScalar) ModeScalar {
    backend();
    return value;
}
fn archEcho(value: ArchScalar) ArchScalar {
    backend();
    return value;
}
const ArtifactScalar = if (builtin.output_mode == .Lib) i32 else i64;
fn artifactEcho(value: ArtifactScalar) ArtifactScalar {
    backend();
    return value;
}
// Generated tags vary by server version, so exercise them in the metadata probe.
const NodeTag = blk: {
    @setEvalBranchQuota(1000000);
    break :blk sql.Enum(.{ .extension = config.name, .name = "node_tag" }, z.node.Tag);
};
const Text = sql.Enum(.{ .extension = config.name, .name = "text" }, enum { ok });
const Point = sql.Enum(.{ .extension = config.name, .name = "point" }, enum { ok });
const BasePoint = sql.Custom(.{ .extension = config.name, .name = "point" }, Codec);
pub const items = if (std.mem.eql(u8, config.name, "artifact_metadata")) .{
    ddl.function("artifact_echo", "demo_artifact", artifactEcho, .{}),
} else if (std.mem.eql(u8, config.name, "target_metadata")) .{
    ddl.define(NodeTag),
    ddl.function("mode_echo", "demo_mode", modeEcho, .{}),
    ddl.function("arch_echo", "demo_arch", archEcho, .{}),
} else if (std.mem.eql(u8, config.name, "fix5_text")) .{ddl.define(Text)} else if (std.mem.eql(u8, config.name, "fix5_point")) .{ddl.define(Point)} else if (std.mem.eql(u8, config.name, "fix5_base")) .{ddl.base(BasePoint, "demo_token_in", "demo_token_out")} else .{
    ddl.function("echo", "demo_echo", echo, .{}),
    ddl.function("echo", "demo_integer", integer, .{ .strict = true }),
    ddl.function("echo_array", "demo_array", array, .{}),
    ddl.function("echo_nested", "demo_nested", nested, .{}),
    ddl.define(Nested),
    ddl.define(Row),
    ddl.define(Mood),
    // pg_catalog.int4in(cstring) has the same input signature but returns integer.
    ddl.base(Token, "int4in", "int4out"),
    ddl.setFunction("series", "demo_series", series, .{}),
    ddl.aggregate("ddl_initialized", "demo_strict_step", mismatch, "demo_strict_final", final, .{ .initial = "10", .step = .{ .strict = true } }),
    ddl.aggregate("ddl_zero", "demo_zero_step", empty, "demo_zero_final", final, .{ .initial = "10", .step = .{ .strict = true } }),
    ddl.aggregate("ddl_matched", "demo_match_step", match, "demo_match_final", final, .{ .step = .{ .strict = true } }),
    // The pg_catalog functions with these signatures subtract and negate.
    ddl.aggregate("ddl_collision", "int8mi", match, "int8um", final, .{ .step = .{ .strict = true } }),
};
