const pg = @import("pgzx_pgsys");
const function = @import("function.zig");
const fmgr = @import("../fmgr.zig");
const err = @import("../err.zig");

fn validate(comptime transition: anytype, comptime final: anytype) void {
    const Step = function.signature(transition);
    const Final = function.signature(final);
    if (Step.inputs.len == 0) @compileError("pgzx.sql: aggregate transition requires a state argument");
    if (Final.inputs.len != 1) @compileError("pgzx.sql: aggregate final requires exactly one state argument");
    const state = Step.inputs[0];
    if (state.kind == .void_result or state.kind == .cstring)
        @compileError("pgzx.sql: aggregate state must be a concrete SQL type");
    if (state.oid != Step.result.oid or state.oid != Final.inputs[0].oid)
        @compileError("pgzx.sql: aggregate transition and final state types must match");
    if (Step.result.nullable and (!state.nullable or !Final.inputs[0].nullable))
        @compileError("pgzx.sql: nullable aggregate state requires optional transition and final state arguments");
}

/// Register ordinary aggregate support functions, not a CREATE AGGREGATE DDL.
/// SQL owns INITCOND and STRICT policy. Optional inputs require non-STRICT SQL;
/// required state inputs need STRICT SQL (or a non-NULL INITCOND for transition).
/// PostgreSQL copies by-reference transition results out of per-call memory.
/// Callbacks must not retain arguments between calls or mutate final input state.
/// No internal state, window, combine/serialization, or moving-aggregate mode.
/// FunctionCallInfo injection and error unions follow sql.function's contract.
pub inline fn aggregate(comptime transition_name: []const u8, comptime transition: anytype, comptime final_name: []const u8, comptime final: anytype) void {
    comptime validate(transition, final);
    register(transition_name, transition);
    register(final_name, final);
}

inline fn register(comptime name: []const u8, comptime callback: anytype) void {
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const nd = invoke(callback, fcinfo) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = nd.isnull;
            return if (nd.isnull) 0 else nd.value;
        }
    };
    fmgr.PG_FUNCTION_INFO_V1(name);
    @export(&Wrapper.call, .{ .name = name });
}

/// Check native context before the shared scalar ABI validates/decodes storage.
/// Keep output in the executor's call context: nodeAgg owns promotion and frees
/// replaced by-reference state. Allocating every result in aggcontext would leak.
pub fn invoke(comptime callback: anytype, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
    if (fcinfo == null or fcinfo.*.flinfo == null) return error.SqlTypeMismatch;
    if (try err.wrap(pg.AggCheckCallContext, .{ fcinfo, @as([*c]pg.MemoryContext, null) }) != pg.AGG_CONTEXT_AGGREGATE)
        return error.SqlAggregateContext;
    return function.invoke(callback, fcinfo);
}
