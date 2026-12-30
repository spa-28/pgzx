const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const fmgr = @import("../fmgr.zig");
const args = fmgr.args;
const err = @import("../err.zig");
const elog = @import("../elog.zig");
const mem = @import("../mem.zig");

/// Private SRF frames and aggregate boxes live until their context resets.
/// PostgreSQL guarantees MAXALIGN, but not every SDK supports aligned palloc.
/// Only the original allocation may be freed if registration fails.
pub fn allocState(comptime T: type, memory: *mem.MemoryContextAllocator) !struct { ptr: *T, storage: []u8 } {
    const padding = if (@alignOf(T) > pg.MAXIMUM_ALIGNOF) @alignOf(T) - 1 else 0;
    const storage = try memory.allocator().alloc(u8, @sizeOf(T) + padding);
    const aligned = if (padding == 0) storage else std.mem.alignInBytes(storage, @alignOf(T)).?;
    return .{ .ptr = @ptrCast(@alignCast(aligned.ptr)), .storage = storage };
}

/// Shared SQL inputs; Injected is a non-SQL callback parameter, if any.
pub fn inputSignature(comptime callback: anytype, comptime Injected: ?type) type {
    const info = switch (@typeInfo(@TypeOf(callback))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: expected a function callback"),
    };
    var input_buffer: [info.param_types.len]codec.Descriptor = undefined;
    var sql_index: usize = 0;
    var has_call_info = false;
    var has_injected = false;
    var allows_null = false;
    for (info.param_types) |param| {
        const T = param orelse @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: unresolved parameter", .{sql_index + 1}));
        if (T == pg.FunctionCallInfo) {
            if (has_call_info) @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d}: repeated FunctionCallInfo", .{sql_index + 1}));
            has_call_info = true;
            continue;
        }
        if (Injected != null and T == Injected.?) {
            if (has_injected) @compileError("pgzx.sql: repeated output sink");
            has_injected = true;
            continue;
        }
        const d = codec.describe(T) orelse @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: {s}", .{ sql_index + 1, @typeName(T) }));
        if (d.kind == .void_result) @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: void", .{sql_index + 1}));
        input_buffer[sql_index] = d;
        allows_null = allows_null or d.nullable;
        sql_index += 1;
    }
    if (info.attrs.varargs) @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: varargs", .{sql_index + 1}));
    if (Injected != null and !has_injected) @compileError("pgzx.sql: missing output sink");
    const descriptors = input_buffer[0..sql_index].*;
    const nullable = allows_null;
    return struct {
        pub const inputs = descriptors;
        pub const allows_null_input = nullable;
    };
}

pub fn signature(comptime callback: anytype) type {
    const Inputs = inputSignature(callback, null);
    const Return = @typeInfo(@TypeOf(callback)).@"fn".return_type orelse @compileError("pgzx.sql: result has no SQL type: unresolved result");
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    const ret = codec.describe(Result) orelse @compileError("pgzx.sql: result has no SQL type: " ++ @typeName(Result));
    return struct {
        pub const inputs = Inputs.inputs;
        pub const result = ret;
        pub const allows_null_input = Inputs.allows_null_input;
    };
}

/// FMGR callbacks must not alias PostgreSQL entry points with a different ABI.
pub fn validateSymbol(comptime symbol: []const u8) void {
    if (std.mem.startsWith(u8, symbol, "pg_finfo_") or std.mem.eql(u8, symbol, "Pg_magic_func") or
        std.mem.startsWith(u8, symbol, "_PG_")) @compileError("pgzx.sql: reserved callback symbol");
    const invalid = "pgzx.sql: callback symbol must be a C identifier";
    if (symbol.len == 0) @compileError(invalid);
    for (symbol, 0..) |ch, i| {
        if (!(std.ascii.isAlphabetic(ch) or ch == '_' or (i != 0 and std.ascii.isDigit(ch))))
            @compileError(invalid);
    }
}

pub inline fn exportCallback(comptime name: []const u8, comptime wrapper: *const fn (pg.FunctionCallInfo) callconv(.c) pg.Datum) void {
    comptime validateSymbol(name);
    fmgr.PG_FUNCTION_INFO_V1(name);
    @export(wrapper, .{ .name = name });
}

/// Export a checked scalar callback. Handwritten SQL remains authoritative.
pub inline fn function(comptime name: []const u8, comptime callback: anytype) void {
    _ = signature(callback);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const nd = invoke(callback, fcinfo) catch |e| raiseSql(e);
            fcinfo.*.isnull = nd.isnull;
            return if (nd.isnull) 0 else nd.value;
        }
    };
    exportCallback(name, &Wrapper.call);
}

/// A callback can catch PGErrorStack and return a fallback or another error.
/// Check before unwrapping its result, but never rethrow a report consumed
/// by a native error handler (for example during subtransaction rollback).
pub inline fn callChecked(comptime Result: type, comptime callback: anytype, arguments: anytype) !Result {
    const generation = err.errorGeneration();
    const result = @call(.no_suspend, callback, arguments);
    if (err.hasReportSince(generation)) return error.PGErrorStack;
    if (@typeInfo(@TypeOf(result)) == .error_union and generation != err.errorGeneration()) {
        // A poisoned SPI frame still refuses work after explicit recovery.
        // Its sentinel no longer refers to an ErrorData we can rethrow.
        if (result) |_| {} else |e| {
            if (@as(anyerror, e) == error.PGErrorStack) return error.SqlErrorAlreadyHandled;
        }
    }
    return result;
}

/// Keep all Zig cleanup inside the error-returning side of the FMGR boundary.
pub fn invoke(comptime f: anytype, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
    const S = signature(f);
    const destination = pg.CurrentMemoryContext;
    const declared = try validateCall(S, fcinfo, false);
    defer declared.deinit();
    if (declared.result_oid != try S.result.resolve()) return error.SqlTypeMismatch;
    const callArgs = try decodeArguments(f, fcinfo, declared.input_oids, {}, .argument);
    const Return = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    const value = try callChecked(Result, f, callArgs);
    return codec.encode(Result, value, declared.result_oid, destination);
}

const Call = struct {
    result_oid: pg.Oid,
    input_oids: [*c]pg.Oid,

    pub fn deinit(self: Call) void {
        if (self.input_oids != null) pg.pfree(self.input_oids);
    }
};

pub fn validateCall(comptime S: type, fcinfo: pg.FunctionCallInfo, returns_set: bool) !Call {
    if (fcinfo == null) return error.SqlTypeMismatch;
    const info = fcinfo.*.flinfo;
    if (info == null or info.*.fn_oid == pg.InvalidOid or info.*.fn_retset != returns_set or
        (S.allows_null_input and info.*.fn_strict)) return error.SqlTypeMismatch;
    if (comptime @hasDecl(S, "strict")) {
        if (info.*.fn_strict != S.strict) return error.SqlTypeMismatch;
    }
    var oids: [*c]pg.Oid = null;
    errdefer if (oids != null) pg.pfree(oids);
    var n: c_int = 0;
    const result_oid = try err.wrap(pg.get_func_signature, .{ info.*.fn_oid, &oids, &n });
    if (n != S.inputs.len) return error.SqlTypeMismatch;
    if (fcinfo.*.nargs != n) {
        // InputFunctionCall passes (cstring, typioparam, typmod) even when
        // pg_proc declares just cstring. Only the registered custom type input
        // may ignore those native extras; ordinary SQL calls stay exact.
        if (comptime @hasDecl(S, "result") and @TypeOf(S.result) == codec.Descriptor and S.inputs.len == 1) {
            if (S.result.kind != .custom or S.inputs[0].kind != .cstring or
                fcinfo.*.nargs != 3 or !info.*.fn_strict)
                return error.SqlTypeMismatch;
            var input: pg.Oid = undefined;
            var parameter: pg.Oid = undefined;
            try err.wrap(pg.getTypeInputInfo, .{ result_oid, &input, &parameter });
            if (input != info.*.fn_oid) return error.SqlTypeMismatch;
        } else return error.SqlTypeMismatch;
    }
    // Validate every declared input before fetching any value/NULL flag. Domain
    // reads are permitted only when their exact base identity matches.
    inline for (S.inputs, 0..) |d, i| {
        const expected = try d.resolve();
        if (oids[i] != expected and try err.wrap(pg.getBaseType, .{oids[i]}) != expected)
            return error.SqlTypeMismatch;
    }
    return .{ .result_oid = result_oid, .input_oids = oids };
}

pub fn decodeArguments(comptime f: anytype, fcinfo: pg.FunctionCallInfo, oids: [*c]pg.Oid, injected: anytype, storage: codec.Storage) !std.meta.ArgsTuple(@TypeOf(f)) {
    var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    comptime var index: u32 = 0;
    inline for (0..call_args.len) |i| {
        const T = @TypeOf(call_args[i]);
        if (T == pg.FunctionCallInfo) {
            call_args[i] = fcinfo;
        } else if (@TypeOf(injected) != void and T == @TypeOf(injected)) {
            call_args[i] = injected;
        } else {
            call_args[i] = try codec.decode(T, try args.mustGetArgNullable(fcinfo, index), oids[index], storage);
            index += 1;
        }
    }
    return call_args;
}

pub fn raiseSql(e: anyerror) noreturn {
    switch (e) {
        error.SqlTypeMismatch => report(pg.ERRCODE_DATATYPE_MISMATCH, e),
        error.SqlSetContext, error.SqlAggregateContext, error.SqlTriggerContext, error.SqlEventTriggerContext => report(pg.ERRCODE_FEATURE_NOT_SUPPORTED, e),
        error.SqlEventTriggerPhase => report(pg.ERRCODE_E_R_I_E_EVENT_TRIGGER_PROTOCOL_VIOLATED, e),
        error.SqlTriggerOperation => report(pg.ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED, e),
        error.SqlTriggerColumn => report(pg.ERRCODE_UNDEFINED_COLUMN, e),
        error.UnexpectedNullValue => report(pg.ERRCODE_NULL_VALUE_NOT_ALLOWED, e),
        error.InvalidSqlText => report(pg.ERRCODE_CHARACTER_NOT_IN_REPERTOIRE, e),
        error.UnknownEnumLabel, error.InvalidCustomText => report(pg.ERRCODE_INVALID_TEXT_REPRESENTATION, e),
        error.InvalidCustomLength => report(pg.ERRCODE_INVALID_BINARY_REPRESENTATION, e),
        error.SqlValueTooLarge => report(pg.ERRCODE_PROGRAM_LIMIT_EXCEEDED, e),
        error.BorrowedResult => report(pg.ERRCODE_INVALID_PARAMETER_VALUE, e),
        else => elog.throwAsPostgresError(@src(), e),
    }
}

fn report(comptime code: c_int, e: anyerror) noreturn {
    elog.ereport(@src(), .Error, .{ elog.errcode(code), elog.errmsg("SQL conversion failed: {s}", .{@errorName(e)}) });
    unreachable;
}
