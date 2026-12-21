const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const fmgr = @import("../fmgr.zig");
const args = fmgr.args;
const err = @import("../err.zig");
const elog = @import("../elog.zig");

pub fn signature(comptime callback: anytype) type {
    const info = switch (@typeInfo(@TypeOf(callback))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: expected a function callback"),
    };
    var input_buffer: [info.param_types.len]codec.Descriptor = undefined;
    var sql_index: usize = 0;
    var has_call_info = false;
    var allows_null = false;
    for (info.param_types) |param| {
        const T = param orelse @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: unresolved parameter", .{sql_index + 1}));
        if (T == pg.FunctionCallInfo) {
            if (has_call_info) @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d}: repeated FunctionCallInfo", .{sql_index + 1}));
            has_call_info = true;
            continue;
        }
        const d = codec.describe(T) orelse @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: {s}", .{ sql_index + 1, @typeName(T) }));
        if (d.kind == .void_result) @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: void", .{sql_index + 1}));
        input_buffer[sql_index] = d;
        allows_null = allows_null or d.nullable;
        sql_index += 1;
    }
    if (info.attrs.varargs) @compileError(std.fmt.comptimePrint("pgzx.sql: argument {d} has no SQL type: varargs", .{sql_index + 1}));
    const Return = info.return_type orelse @compileError("pgzx.sql: result has no SQL type: unresolved result");
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    const ret = codec.describe(Result) orelse @compileError("pgzx.sql: result has no SQL type: " ++ @typeName(Result));
    const descriptors = input_buffer[0..sql_index].*;
    const nullable = allows_null;
    return struct {
        pub const inputs = descriptors;
        pub const result = ret;
        pub const allows_null_input = nullable;
    };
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
    fmgr.PG_FUNCTION_INFO_V1(name);
    @export(&Wrapper.call, .{ .name = name });
}

/// Keep all Zig cleanup inside the error-returning side of the FMGR boundary.
pub fn invoke(comptime f: anytype, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
    const S = signature(f);
    if (fcinfo == null) return error.SqlTypeMismatch;
    const destination = pg.CurrentMemoryContext;
    const info = fcinfo.*.flinfo;
    if (info == null or info.*.fn_oid == pg.InvalidOid or info.*.fn_retset or
        (S.allows_null_input and info.*.fn_strict)) return error.SqlTypeMismatch;
    var oids: [*c]pg.Oid = null;
    var n: c_int = 0;
    const result_oid = try err.wrap(pg.get_func_signature, .{ info.*.fn_oid, &oids, &n });
    defer if (oids != null) pg.pfree(oids);
    if (n != S.inputs.len or fcinfo.*.nargs != n or result_oid != S.result.oid)
        return error.SqlTypeMismatch;

    var callArgs: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    comptime var index: u32 = 0;
    inline for (0..callArgs.len) |i| {
        const T = @TypeOf(callArgs[i]);
        if (T == pg.FunctionCallInfo) {
            callArgs[i] = fcinfo;
        } else {
            callArgs[i] = try codec.decode(T, try args.mustGetArgNullable(fcinfo, index), oids[index], .argument);
            index += 1;
        }
    }
    const Return = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    const value = if (@typeInfo(Return) == .error_union)
        try @call(.no_suspend, f, callArgs)
    else
        @call(.no_suspend, f, callArgs);
    return codec.encode(Result, value, result_oid, destination);
}

pub fn raiseSql(e: anyerror) noreturn {
    switch (e) {
        error.SqlTypeMismatch => report(pg.ERRCODE_DATATYPE_MISMATCH, e),
        error.UnexpectedNullValue => report(pg.ERRCODE_NULL_VALUE_NOT_ALLOWED, e),
        error.InvalidSqlText => report(pg.ERRCODE_CHARACTER_NOT_IN_REPERTOIRE, e),
        error.SqlValueTooLarge => report(pg.ERRCODE_PROGRAM_LIMIT_EXCEEDED, e),
        error.BorrowedResult => report(pg.ERRCODE_INVALID_PARAMETER_VALUE, e),
        else => elog.throwAsPostgresError(@src(), e),
    }
}

fn report(comptime code: c_int, e: anyerror) noreturn {
    elog.ereport(@src(), .Error, .{ elog.errcode(code), elog.errmsg("SQL conversion failed: {s}", .{@errorName(e)}) });
    unreachable;
}
