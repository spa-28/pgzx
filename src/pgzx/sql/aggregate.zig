const pg = @import("pgzx_pgsys");
const function = @import("function.zig");
const err = @import("../err.zig");

pub fn signature(comptime transition: anytype, comptime finalize: anytype) type {
    const Step = function.signature(transition);
    const Final = function.signature(finalize);
    if (Step.inputs.len == 0) @compileError("pgzx.sql: aggregate transition requires a state argument");
    if (Final.inputs.len != 1) @compileError("pgzx.sql: aggregate final requires exactly one state argument");
    const State = Step.inputs[0];
    if (State.kind == .void_result or State.kind == .cstring)
        @compileError("pgzx.sql: aggregate state must be a concrete SQL type");
    if (!State.sameType(Step.result) or !State.sameType(Final.inputs[0]))
        @compileError("pgzx.sql: aggregate transition and final state types must match");
    if (Step.result.nullable and (!State.nullable or !Final.inputs[0].nullable))
        @compileError("pgzx.sql: nullable aggregate state requires optional transition and final state arguments");
    return struct {
        pub const step = Step;
        pub const final = Final;
        pub const state = State;
        pub const inputs = Step.inputs[1..];
    };
}

/// Register ordinary aggregate support functions, not a CREATE AGGREGATE DDL.
/// SQL owns INITCOND and STRICT policy. Optional inputs require non-STRICT SQL;
/// required state inputs need STRICT SQL (or a non-NULL INITCOND for transition).
/// PostgreSQL copies by-reference transition results out of per-call memory.
/// Callbacks must not retain arguments between calls or mutate final input state.
/// No internal state, window, combine/serialization, or moving-aggregate mode.
/// FunctionCallInfo injection and error unions follow sql.function's contract.
pub inline fn aggregate(comptime transition_name: []const u8, comptime transition: anytype, comptime final_name: []const u8, comptime final: anytype) void {
    _ = signature(transition, final);
    register(transition_name, transition);
    register(final_name, final);
}

pub inline fn register(comptime name: []const u8, comptime callback: anytype) void {
    registerWithContext(name, callback, .aggregate);
}

pub const CallContext = enum { aggregate, aggregate_or_window, window };

pub inline fn registerWithContext(comptime name: []const u8, comptime callback: anytype, comptime context: CallContext) void {
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const nd = invokeWithContext(callback, fcinfo, context) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = nd.isnull;
            return if (nd.isnull) 0 else nd.value;
        }
    };
    function.exportCallback(name, &Wrapper.call);
}

/// Check native context before the shared scalar ABI validates/decodes storage.
/// Keep output in the executor's call context: nodeAgg owns promotion and frees
/// replaced by-reference state. Allocating every result in aggcontext would leak.
pub fn invoke(comptime callback: anytype, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
    return invokeWithContext(callback, fcinfo, .aggregate);
}

pub fn checkContext(fcinfo: pg.FunctionCallInfo, comptime policy: CallContext) !void {
    if (fcinfo == null or fcinfo.*.flinfo == null) return error.SqlTypeMismatch;
    const context = try err.wrap(pg.AggCheckCallContext, .{ fcinfo, @as([*c]pg.MemoryContext, null) });
    const allowed = switch (policy) {
        .aggregate => context == pg.AGG_CONTEXT_AGGREGATE,
        .aggregate_or_window => context == pg.AGG_CONTEXT_AGGREGATE or context == pg.AGG_CONTEXT_WINDOW,
        .window => context == pg.AGG_CONTEXT_WINDOW,
    };
    if (!allowed) return error.SqlAggregateContext;
}

pub fn invokeWithContext(comptime callback: anytype, fcinfo: pg.FunctionCallInfo, comptime context: CallContext) !pg.NullableDatum {
    try checkContext(fcinfo, context);
    return function.invoke(callback, fcinfo);
}
