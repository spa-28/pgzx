const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const function = @import("function.zig");
const fmgr = @import("../fmgr.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");

fn columnCount(comptime T: type) usize {
    // Native scalar wrappers are structs too. Resolve them before row fields.
    if (codec.describe(T)) |d| {
        if (d.kind == .void_result) @compileError("pgzx.sql: set element cannot be void");
        return 1;
    }
    const info = @typeInfo(T);
    if (info != .@"struct" or info.@"struct".is_tuple or info.@"struct".field_names.len == 0)
        @compileError("pgzx.sql: set element must be a scalar or named row struct");
    return info.@"struct".field_names.len;
}

fn columns(comptime T: type) [columnCount(T)]codec.Descriptor {
    if (comptime codec.describe(T)) |d| return .{d};
    const info = @typeInfo(T);
    var result: [columnCount(T)]codec.Descriptor = undefined;
    for (info.@"struct".field_names, info.@"struct".field_types, info.@"struct".field_attrs, 0..) |name, Field, attrs, i| {
        const d = codec.describe(Field) orelse @compileError("pgzx.sql: set field has no SQL type: " ++ name);
        if (d.kind == .void_result or attrs.@"comptime") @compileError("pgzx.sql: invalid set field: " ++ name);
        result[i] = d;
    }
    return result;
}

/// Materialized output sink, valid only during its setFunction callback.
/// put copies each value into the per-query tuplestore before returning.
/// Callback-owned allocations are not per-row scratch; manage those normally.
pub fn SetOf(comptime T: type) type {
    const descriptors = comptime columns(T);
    return struct {
        pub const Row = T;
        const Self = @This();
        store: ?*pg.Tuplestorestate,
        descriptor: pg.TupleDesc,
        scratch: pg.MemoryContext,

        pub fn put(self: *Self, value: T) !void {
            const old = pg.MemoryContextSwitchTo(self.scratch);
            defer _ = pg.MemoryContextSwitchTo(old);
            defer pg.MemoryContextReset(self.scratch);
            var values: [descriptors.len]pg.Datum = undefined;
            var nulls: [descriptors.len]bool = undefined;
            if (comptime codec.describe(T) != null) {
                const nd = try codec.encode(T, value, descriptors[0].oid, self.scratch);
                values[0] = nd.value;
                nulls[0] = nd.isnull;
            } else {
                const info = @typeInfo(T).@"struct";
                inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                    const nd = try codec.encode(Field, @field(value, name), descriptors[i].oid, self.scratch);
                    values[i] = nd.value;
                    nulls[i] = nd.isnull;
                }
            }
            try err.wrap(pg.tuplestore_putvalues, .{ self.store, self.descriptor, &values, &nulls });
        }
    };
}

fn signature(comptime callback: anytype) type {
    const info = switch (@typeInfo(@TypeOf(callback))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: expected a function callback"),
    };
    var Sink: ?type = null;
    for (info.param_types) |param| {
        const P = param orelse continue;
        if (@typeInfo(P) != .pointer) continue;
        const pointer = @typeInfo(P).pointer;
        if (pointer.size != .one or pointer.attrs.@"const") continue;
        const Child = pointer.child;
        if (@typeInfo(Child) == .@"struct" and @hasDecl(Child, "Row") and @TypeOf(Child.Row) == type and Child == SetOf(Child.Row)) {
            if (Sink != null) @compileError("pgzx.sql: repeated output sink");
            Sink = Child;
        }
    }
    const Output = Sink orelse @compileError("pgzx.sql: set callback requires *sql.SetOf(T)");
    const Inputs = function.inputSignature(callback, *Output);
    const Return = info.return_type orelse @compileError("pgzx.sql: unresolved set callback result");
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    if (Result != void) @compileError("pgzx.sql: set callback must return void or !void");
    return struct {
        pub const inputs = Inputs.inputs;
        pub const allows_null_input = Inputs.allows_null_input;
        pub const SinkType = Output;
    };
}

/// Export a materialized scalar SETOF or positional RETURNS TABLE callback.
pub inline fn setFunction(comptime name: []const u8, comptime callback: anytype) void {
    _ = signature(callback);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            invoke(callback, fcinfo) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = true;
            return 0;
        }
    };
    fmgr.PG_FUNCTION_INFO_V1(name);
    @export(&Wrapper.call, .{ .name = name });
}

fn validateDescriptor(comptime T: type, desc: pg.TupleDesc) !void {
    const descriptors = comptime columns(T);
    if (desc == null) return error.SqlTypeMismatch;
    // Native access avoids translated flexible arrays (PG15) and bitfields
    // (PG19). Tuple formation does not coerce typmods: fail closed before the
    // callback, even for empty output. Dropped attributes return InvalidOid.
    var oid: pg.Oid = undefined;
    var typmod: i32 = undefined;
    inline for (descriptors, 0..) |d, i| {
        if (!pg.pgzx_tuple_attribute(desc, @intCast(i + 1), &oid, &typmod) or
            oid != d.oid or typmod != -1) return error.SqlTypeMismatch;
    }
    if (pg.pgzx_tuple_attribute(desc, @intCast(descriptors.len + 1), &oid, &typmod))
        return error.SqlTypeMismatch;
}

/// Error-returning side of the FMGR boundary; no callback state escapes it.
pub fn invoke(comptime callback: anytype, fcinfo: pg.FunctionCallInfo) !void {
    const S = signature(callback);
    const declared = try function.validateCall(S, fcinfo, true);
    defer declared.deinit();
    const node = fcinfo.*.resultinfo;
    if (node == null or node.*.type != pg.T_ReturnSetInfo) return error.SqlSetContext;
    // Only cast after checking the native node tag.
    const result: *pg.ReturnSetInfo = @ptrCast(@alignCast(node));
    if (result.econtext == null or result.econtext.*.type != pg.T_ExprContext or
        result.econtext.*.ecxt_per_query_memory == null or result.expectedDesc == null or
        result.allowedModes & pg.SFRM_Materialize == 0) return error.SqlSetContext;

    const T = S.SinkType.Row;
    try validateDescriptor(T, result.expectedDesc);
    if (comptime codec.describe(T)) |d| {
        if (declared.result_oid != d.oid) return error.SqlTypeMismatch;
    } else {
        var descriptor: pg.TupleDesc = null;
        const kind = try err.wrap(pg.get_call_result_type, .{ fcinfo, @as([*c]pg.Oid, null), &descriptor });
        if (kind == pg.TYPEFUNC_COMPOSITE) {
            try validateDescriptor(T, descriptor);
        } else {
            // PostgreSQL classifies a one-column RETURNS TABLE as scalar.
            const descriptors = comptime columns(T);
            if (kind != pg.TYPEFUNC_SCALAR or descriptors.len != 1 or declared.result_oid != descriptors[0].oid)
                return error.SqlTypeMismatch;
        }
    }
    var scratch = try mem.createAllocSetContext("pgzx set row", .{ .parent = pg.CurrentMemoryContext });
    defer scratch.deinit();
    var sink = S.SinkType{ .store = null, .descriptor = null, .scratch = scratch.ctx };
    // Decode/validate all SQL inputs before initializing output or calling Zig.
    const call_args = try function.decodeArguments(callback, fcinfo, declared.input_oids, &sink);
    try err.wrap(pg.InitMaterializedSRF, .{ fcinfo, @as(pg.uint32, pg.MAT_SRF_USE_EXPECTED_DESC | pg.MAT_SRF_BLESS) });
    sink.store = result.setResult;
    sink.descriptor = result.setDesc;
    const Return = @typeInfo(@TypeOf(callback)).@"fn".return_type.?;
    if (@typeInfo(Return) == .error_union) {
        try @call(.no_suspend, callback, call_args);
    } else {
        @call(.no_suspend, callback, call_args);
    }
}
