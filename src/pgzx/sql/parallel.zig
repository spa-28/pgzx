const std = @import("std");
const ordinary = @import("aggregate.zig");
const function = @import("function.zig");
const managed = @import("aggregate_state.zig");

pub fn role(comptime value: anytype, comptime name: []const u8) type {
    const Role = switch (@typeInfo(@TypeOf(value))) {
        .@"struct" => |info| info,
        else => @compileError("pgzx.sql: parallel aggregate " ++ name ++ " role must provide .symbol and .func"),
    };
    if (!@hasField(@TypeOf(value), "symbol") or !@hasField(@TypeOf(value), "func"))
        @compileError("pgzx.sql: parallel aggregate " ++ name ++ " role requires .symbol and .func");
    if (Role.field_names.len != 2)
        @compileError("pgzx.sql: parallel aggregate " ++ name ++ " role accepts only .symbol and .func");
    const export_symbol: []const u8 = value.symbol;
    if (export_symbol.len == 0) @compileError("pgzx.sql: parallel aggregate callback symbol must not be empty");
    return struct {
        pub const symbol = export_symbol;
        pub const func = value.func;
    };
}

fn callbacks(comptime value: anytype) type {
    const Callbacks = switch (@typeInfo(@TypeOf(value))) {
        .@"struct" => |info| info,
        else => @compileError("pgzx.sql: parallel aggregate requires .step, .combine and .final roles"),
    };
    if (!@hasField(@TypeOf(value), "step") or !@hasField(@TypeOf(value), "combine") or !@hasField(@TypeOf(value), "final"))
        @compileError("pgzx.sql: parallel aggregate requires .step, .combine and .final roles");
    const Step = role(value.step, "step");
    const internal = managed.stateType(Step.func) != null;
    if (internal) {
        if (!@hasField(@TypeOf(value), "serial") or !@hasField(@TypeOf(value), "deserial"))
            @compileError("pgzx.sql: managed internal aggregate requires serial and deserial roles");
    } else if (@hasField(@TypeOf(value), "serial") or @hasField(@TypeOf(value), "deserial"))
        @compileError("pgzx.sql: serial/deserial require managed internal aggregate state");
    if (Callbacks.field_names.len != (if (internal) @as(usize, 5) else 3))
        @compileError("pgzx.sql: unsupported parallel aggregate role");
    const Combine = role(value.combine, "combine");
    const Final = role(value.final, "final");
    const names = if (internal)
        [_][]const u8{ Step.symbol, Combine.symbol, Final.symbol, role(value.serial, "serial").symbol, role(value.deserial, "deserial").symbol }
    else
        [_][]const u8{ Step.symbol, Combine.symbol, Final.symbol };
    for (names, 0..) |name, i| {
        for (names[0..i]) |other| {
            if (std.mem.eql(u8, name, other)) @compileError("pgzx.sql: parallel aggregate callback symbols must be unique");
        }
    }
    if (internal) return struct {
        pub const step = Step;
        pub const combine = Combine;
        pub const final = Final;
        pub const serial = role(value.serial, "serial");
        pub const deserial = role(value.deserial, "deserial");
    };
    return struct {
        pub const step = Step;
        pub const combine = Combine;
        pub const final = Final;
    };
}

/// Reflect partial-aggregate callback types without inspecting their bodies.
pub fn signature(comptime value: anytype) type {
    const C = callbacks(value);
    if (managed.stateType(C.step.func)) |T| return managed.signature(C, T);
    const S = ordinary.signature(C.step.func, C.final.func);
    const M = function.signature(C.combine.func);
    if (M.inputs.len != 2)
        @compileError("pgzx.sql: parallel aggregate combine requires exactly two state arguments");
    if (!S.state.sameType(M.inputs[0]) or !S.state.sameType(M.inputs[1]) or !S.state.sameType(M.result))
        @compileError("pgzx.sql: parallel aggregate combine arguments and result must match the state type");
    if (S.step.result.nullable and (!M.inputs[0].nullable or !M.inputs[1].nullable))
        @compileError("pgzx.sql: nullable step result requires optional parallel combine state arguments");
    if (M.result.nullable and (!M.inputs[0].nullable or !S.final.inputs[0].nullable))
        @compileError("pgzx.sql: nullable parallel combine result requires optional combine state and final input");
    return struct {
        pub const inputs = S.inputs;
        pub const state = S.state;
        pub const step = S.step;
        pub const combine = M;
        pub const final = S.final;
    };
}

/// Register partial aggregate support functions, not aggregate DDL.
pub inline fn aggregate(comptime value: anytype) void {
    const S = signature(value);
    if (@hasDecl(S, "managed")) return managed.register(value, S);
    ordinary.register(value.step.symbol, value.step.func);
    ordinary.register(value.combine.symbol, value.combine.func);
    ordinary.register(value.final.symbol, value.final.func);
}
