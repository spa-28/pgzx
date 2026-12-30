const std = @import("std");
const pg = @import("pgzx_pgsys");
const ordinary = @import("aggregate.zig");
const parallel = @import("parallel.zig");
const function = @import("function.zig");
const codec = @import("codec.zig");
const managed = @import("aggregate_state.zig");

/// MINVFUNC's explicit restart request is not a SQL value.
pub fn Inverse(comptime S: type) type {
    return union(enum) { applied: S, restart };
}

fn fields(comptime value: anytype) []const []const u8 {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"struct" => |info| info.field_names,
        else => @compileError("pgzx.sql: moving aggregate callbacks must be structs"),
    };
}

fn payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}

/// Inverse has a Zig control result but the native ABI returns nullable MSTYPE.
pub fn inverseSignature(comptime callback: anytype, comptime M: type) type {
    const Inputs = function.inputSignature(callback, null);
    const Return = @typeInfo(@TypeOf(callback)).@"fn".return_type orelse
        @compileError("pgzx.sql: unresolved moving inverse result");
    if (payload(Return) != Inverse(M)) @compileError("pgzx.sql: moving inverse must return exact Inverse(M) or !Inverse(M)");
    const State = codec.describe(M) orelse @compileError("pgzx.sql: moving state must be a concrete SQL type");
    if (Inputs.inputs.len == 0 or Inputs.inputs[0].nullable or !State.sameType(Inputs.inputs[0]))
        @compileError("pgzx.sql: moving inverse requires a non-optional matching state argument");
    var descriptor = State;
    descriptor.nullable = true;
    const native_result = descriptor;
    return struct {
        pub const inputs = Inputs.inputs;
        pub const allows_null_input = Inputs.allows_null_input;
        pub const result = native_result;
    };
}

fn sameInputs(comptime left: anytype, comptime right: anytype) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!a.sameType(b)) return false;
    return true;
}

fn output(comptime Branch: type) codec.Descriptor {
    return if (@hasDecl(Branch, "managed")) Branch.final.result.sql else Branch.final.result;
}

/// Reflect both branches without analyzing callback bodies. The branches own
/// independent states; only their SQL input and output identities must match.
pub fn signature(comptime value: anytype) type {
    if (fields(value).len != 2 or !@hasField(@TypeOf(value), "plain") or !@hasField(@TypeOf(value), "moving"))
        @compileError("pgzx.sql: moving aggregate requires only .plain and .moving branches");
    const plain_fields = fields(value.plain);
    if (!@hasField(@TypeOf(value.plain), "step") or !@hasField(@TypeOf(value.plain), "final"))
        @compileError("pgzx.sql: moving plain branch requires step and final");
    if (!@hasField(@TypeOf(value.plain), "combine") and plain_fields.len != 2)
        @compileError("pgzx.sql: unsupported moving plain role");
    const has_final = @hasField(@TypeOf(value.moving), "final");
    if (fields(value.moving).len != (if (has_final) @as(usize, 3) else 2) or
        !@hasField(@TypeOf(value.moving), "step") or !@hasField(@TypeOf(value.moving), "inverse"))
        @compileError("pgzx.sql: moving branch requires step, inverse and optional final only");

    // Validate the bounded plain role set before collecting up to eight symbols.
    const Plain = if (@hasField(@TypeOf(value.plain), "combine"))
        parallel.signature(value.plain)
    else if (managed.stateType(value.plain.step.func)) |T|
        managed.plainSignature(value.plain, T)
    else
        ordinary.signature(value.plain.step.func, value.plain.final.func);
    if (plain_fields.len + fields(value.moving).len > 8) @compileError("pgzx.sql: unsupported parallel aggregate role");
    var symbols: [8][]const u8 = undefined;
    var count: usize = 0;
    inline for (.{ value.plain, value.moving }) |branch| {
        inline for (fields(branch)) |name| {
            const Role = parallel.role(@field(branch, name), name);
            function.validateSymbol(Role.symbol);
            for (symbols[0..count]) |other| {
                if (std.mem.eql(u8, Role.symbol, other)) @compileError("pgzx.sql: moving aggregate callback symbols must be unique");
            }
            symbols[count] = Role.symbol;
            count += 1;
        }
    }
    const Moving = if (managed.stateType(value.moving.step.func)) |T| managed.movingSignature(value.moving, T) else blk: {
        const Step = function.signature(value.moving.step.func);
        if (Step.inputs.len == 0) @compileError("pgzx.sql: moving step requires a state argument");
        if (Step.result.nullable or Step.result.kind == .void_result or Step.result.kind == .cstring)
            @compileError("pgzx.sql: moving step must return a non-optional concrete SQL state");
        if (!Step.result.sameType(Step.inputs[0])) @compileError("pgzx.sql: moving step state and result must match");
        const M = payload(@typeInfo(@TypeOf(value.moving.step.func)).@"fn".return_type.?);
        const InverseCall = inverseSignature(value.moving.inverse.func, M);
        if (!sameInputs(Step.inputs, InverseCall.inputs)) @compileError("pgzx.sql: moving step and inverse arguments must match");
        break :blk if (has_final) branch: {
            const Branch = ordinary.signature(value.moving.step.func, value.moving.final.func);
            break :branch struct {
                pub const inputs = Step.inputs[1..];
                pub const state = Branch.state;
                pub const step = Branch.step;
                pub const inverse = InverseCall;
                pub const final = Branch.final;
            };
        } else branch: {
            if (!output(Plain).sameType(Step.result)) @compileError("pgzx.sql: moving without final requires state matching the plain SQL result");
            break :branch struct {
                pub const inputs = Step.inputs[1..];
                pub const state = Step.inputs[0];
                pub const step = Step;
                pub const inverse = InverseCall;
            };
        };
    };
    // Inverse must accept every row that step accepts, but its state is always non-null.
    for (Moving.inputs, Moving.inverse.inputs[1..]) |step, arg| {
        const inverse = if (@hasDecl(Moving, "managed")) arg.sql else arg;
        if (step.nullable and !inverse.nullable) @compileError("pgzx.sql: moving inverse must accept nullable step inputs");
    }
    if (!sameInputs(Plain.inputs, Moving.inputs)) @compileError("pgzx.sql: plain and moving SQL inputs must match");
    if (has_final and !output(Plain).sameType(output(Moving))) @compileError("pgzx.sql: plain and moving SQL results must match");
    return struct {
        pub const inputs = Plain.inputs;
        pub const plain = Plain;
        pub const moving = Moving;
    };
}

/// Register support callbacks only. PostgreSQL owns branch selection, frame
/// contents and restarts. SQL still declares STRICT and initial conditions.
pub inline fn aggregate(comptime value: anytype) void {
    const S = signature(value);
    if (@hasDecl(S.plain, "managed")) {
        managed.registerRole(value.plain.step, S.plain, .step, .aggregate_or_window);
        managed.registerRole(value.plain.final, S.plain, .final, .aggregate_or_window);
        if (@hasField(@TypeOf(value.plain), "combine")) {
            inline for (.{ managed.Role.combine, .serial, .deserial }) |role| {
                managed.registerRole(@field(value.plain, @tagName(role)), S.plain, role, .aggregate);
            }
        }
    } else {
        ordinary.registerWithContext(value.plain.step.symbol, value.plain.step.func, .aggregate_or_window);
        ordinary.registerWithContext(value.plain.final.symbol, value.plain.final.func, .aggregate_or_window);
        if (@hasField(@TypeOf(value.plain), "combine")) ordinary.register(value.plain.combine.symbol, value.plain.combine.func);
    }
    if (@hasDecl(S.moving, "managed")) {
        managed.registerRole(value.moving.step, S.moving, .step, .window);
        managed.registerRole(value.moving.inverse, S.moving, .inverse, .window);
        managed.registerRole(value.moving.final, S.moving, .final, .window);
        return;
    }
    ordinary.registerWithContext(value.moving.step.symbol, value.moving.step.func, .window);
    if (@hasField(@TypeOf(value.moving), "final")) ordinary.registerWithContext(value.moving.final.symbol, value.moving.final.func, .window);
    const M = payload(@typeInfo(@TypeOf(value.moving.step.func)).@"fn".return_type.?);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const nd = invokeInverse(value.moving.inverse.func, M, fcinfo) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = nd.isnull;
            return if (nd.isnull) 0 else nd.value;
        }
    };
    function.exportCallback(value.moving.inverse.symbol, &Wrapper.call);
}

pub fn invokeInverse(comptime callback: anytype, comptime M: type, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
    const S = inverseSignature(callback, M);
    try ordinary.checkContext(fcinfo, .window);
    const destination = pg.CurrentMemoryContext;
    const declared = try function.validateCall(S, fcinfo, false);
    defer declared.deinit();
    if (declared.result_oid != try S.result.resolve()) return error.SqlTypeMismatch;
    const call_args = try function.decodeArguments(callback, fcinfo, declared.input_oids, {}, .argument);
    const result = try function.callChecked(Inverse(M), callback, call_args);
    return switch (result) {
        .applied => |state| codec.encode(M, state, declared.result_oid, destination),
        .restart => .{ .value = 0, .isnull = true },
    };
}
