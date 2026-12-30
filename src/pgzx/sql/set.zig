const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const function = @import("function.zig");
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

pub fn columns(comptime T: type) [columnCount(T)]codec.Descriptor {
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

fn baseType(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}

// A named result expands natively. PostgreSQL also gives a single OUT
// composite the same result OID; an actual record field remains one Datum.
pub fn expandedType(comptime T: type) type {
    if (codec.describe(T)) |d| return if (d.kind == .named_composite) baseType(T) else void;
    const info = @typeInfo(T).@"struct";
    if (info.field_types.len == 1) {
        const F = info.field_types[0];
        if (codec.describe(F)) |d| return if (d.kind == .named_composite) baseType(F) else void;
    }
    return void;
}

// Physical result representation is determined by pg_proc and the native call
// descriptor, not by the number of Zig fields or expectedDesc alone.
pub const Layout = struct {
    result_oid: pg.Oid,
    descriptor: pg.TupleDesc,
    expanded: bool,
    tuple: bool,

    fn checkDescriptor(self: Layout, comptime T: type, desc: pg.TupleDesc) !void {
        const E = comptime expandedType(T);
        if (comptime E != void) {
            if (self.expanded) return validateDescriptor(E.RowType, desc);
        }
        if (self.tuple or desc != null) try validateDescriptor(T, desc);
    }

    pub fn validate(self: Layout, comptime T: type) !void {
        const E = comptime expandedType(T);
        if (comptime E != void) {
            if (self.expanded and self.result_oid != try codec.resolve(E)) return error.SqlTypeMismatch;
        }
        if (comptime codec.describe(T)) |d| {
            if (self.result_oid != try d.resolve()) return error.SqlTypeMismatch;
        } else if (!self.tuple) {
            const outputs = comptime columns(T);
            if (outputs.len != 1 or self.result_oid != try outputs[0].resolve()) return error.SqlTypeMismatch;
        }
        // Compare current nested identities with the held physical OIDs, even
        // for NULL and before touching borrowed fields.
        try self.checkDescriptor(T, self.descriptor);
    }

    pub fn validateCurrent(self: Layout, comptime T: type, fcinfo: pg.FunctionCallInfo, nested: *const codec.NestedOids(T)) !void {
        try self.validate(T);
        try nested.validate();
        // A positional row has no named codec for its SQL result type. Recheck
        // the live native descriptor, not just the executor's original copy.
        if (self.tuple and self.result_oid != pg.RECORDOID)
            _ = try Layout.forCall(T, fcinfo, self.result_oid);
    }

    pub fn forCall(comptime T: type, fcinfo: pg.FunctionCallInfo, result_oid: pg.Oid) !Layout {
        var desc: pg.TupleDesc = null;
        const kind = try err.wrap(pg.get_call_result_type, .{ fcinfo, @as([*c]pg.Oid, null), &desc });
        var layout = Layout{ .result_oid = result_oid, .descriptor = desc, .expanded = false, .tuple = false };
        const E = comptime expandedType(T);
        if (comptime E != void) {
            layout.expanded = result_oid == try codec.resolve(E);
        }
        if (layout.expanded) {
            if (kind != pg.TYPEFUNC_COMPOSITE) return error.SqlTypeMismatch;
        } else if (comptime codec.describe(T) != null) {
            if (kind != pg.TYPEFUNC_SCALAR) return error.SqlTypeMismatch;
        } else {
            if (kind == pg.TYPEFUNC_COMPOSITE) {
                layout.tuple = true;
            } else if (kind != pg.TYPEFUNC_SCALAR) return error.SqlTypeMismatch;
        }
        try layout.validate(T);
        const result: *pg.ReturnSetInfo = @ptrCast(@alignCast(fcinfo.*.resultinfo));
        if (result.expectedDesc != null) try layout.checkDescriptor(T, result.expectedDesc);
        return layout;
    }
};

/// Materialized output sink, valid only during its setFunction callback.
/// put copies each value into the per-query tuplestore before returning.
/// An expanded composite must be present: only its fields have NULL flags.
/// Use a stream to return SQL NULL as a whole composite in a target list.
/// Callback-owned allocations are not per-row scratch; manage those normally.
pub fn SetOf(comptime T: type) type {
    const descriptors = comptime columns(T);
    return struct {
        pub const Row = T;
        const Self = @This();
        store: ?*pg.Tuplestorestate,
        scratch: pg.MemoryContext,
        fcinfo: pg.FunctionCallInfo,
        layout: Layout,
        nested: codec.NestedOids(T),
        checked_command: pg.CommandId,
        checked_subxid: pg.SubTransactionId,

        // A subabort can undo DDL without advancing the command counter.
        // Reuse a validation only within the same command and subtransaction.
        fn validateIfChanged(self: *Self) !void {
            const current = pg.GetCurrentCommandId(false);
            const subxid = pg.GetCurrentSubTransactionId();
            if (current == self.checked_command and subxid == self.checked_subxid) return;
            try self.layout.validateCurrent(T, self.fcinfo, &self.nested);
            self.checked_command = current;
            self.checked_subxid = subxid;
        }

        pub fn put(self: *Self, value: T) !void {
            const old = pg.MemoryContextSwitchTo(self.scratch);
            defer _ = pg.MemoryContextSwitchTo(old);
            defer pg.MemoryContextReset(self.scratch);
            try self.validateIfChanged();
            const E = comptime expandedType(T);
            if (comptime E != void) {
                if (self.layout.expanded) {
                    const composite: ?E = if (comptime codec.describe(T) != null) value else @field(value, @typeInfo(T).@"struct".field_names[0]);
                    const v = composite orelse return error.UnexpectedNullValue;
                    if (v.origin == .borrowed) return error.BorrowedResult;
                    return self.putRow(E.RowType, v.value);
                }
            }
            if (comptime codec.describe(T) == null) {
                return self.putRow(T, value);
            } else {
                const nd = try self.encodeField(T, value, 1);
                var values: [descriptors.len]pg.Datum = .{nd.value};
                var nulls: [descriptors.len]bool = .{nd.isnull};
                try err.wrap(pg.tuplestore_putvalues, .{ self.store, self.layout.descriptor, &values, &nulls });
            }
        }

        fn encodeField(self: *Self, comptime F: type, value: F, column: c_int) !pg.NullableDatum {
            const nd = try codec.encode(F, value, try columnOid(self.layout.descriptor, column), self.scratch);
            if (comptime codec.hasCustomCodec(F)) try self.validateIfChanged();
            return nd;
        }

        fn putRow(self: *Self, comptime R: type, row: R) !void {
            const info = @typeInfo(R).@"struct";
            var values: [info.field_names.len]pg.Datum = undefined;
            var nulls: [info.field_names.len]bool = undefined;
            inline for (info.field_names, info.field_types, 0..) |name, F, i| {
                const nd = try self.encodeField(F, @field(row, name), @intCast(i + 1));
                values[i] = nd.value;
                nulls[i] = nd.isnull;
            }
            try err.wrap(pg.tuplestore_putvalues, .{ self.store, self.layout.descriptor, &values, &nulls });
        }
    };
}

pub fn signature(comptime callback: anytype) type {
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
        pub const outputs = columns(Output.Row);
        pub const column_names: ?[]const []const u8 = if (codec.describe(Output.Row) == null) @typeInfo(Output.Row).@"struct".field_names else null;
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
    function.exportCallback(name, &Wrapper.call);
}

pub fn columnOid(desc: pg.TupleDesc, column: c_int) !pg.Oid {
    var oid: pg.Oid = undefined;
    var typmod: i32 = undefined;
    if (!pg.pgzx_tuple_attribute(desc, column, &oid, &typmod) or oid == pg.InvalidOid or typmod != -1)
        return error.SqlTypeMismatch;
    return oid;
}

pub fn validateDescriptor(comptime T: type, desc: pg.TupleDesc) !void {
    const descriptors = comptime columns(T);
    if (desc == null) return error.SqlTypeMismatch;
    // Native access avoids translated flexible arrays (PG15) and bitfields
    // (PG19). Tuple formation does not coerce typmods: fail closed before the
    // callback, even for empty output. Dropped attributes return InvalidOid.
    var oid: pg.Oid = undefined;
    var typmod: i32 = undefined;
    inline for (descriptors, 0..) |d, i| {
        if (try columnOid(desc, @intCast(i + 1)) != try d.resolve()) return error.SqlTypeMismatch;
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
    const layout = try Layout.forCall(T, fcinfo, declared.result_oid);
    var scratch = try mem.createAllocSetContext("pgzx set row", .{ .parent = pg.CurrentMemoryContext });
    defer scratch.deinit();
    var sink = S.SinkType{
        .store = null,
        .scratch = scratch.ctx,
        .fcinfo = fcinfo,
        .layout = layout,
        .nested = try codec.NestedOids(T).capture(),
        .checked_command = pg.GetCurrentCommandId(false),
        .checked_subxid = pg.GetCurrentSubTransactionId(),
    };
    // Decode/validate all SQL inputs before initializing output or calling Zig.
    const call_args = try function.decodeArguments(callback, fcinfo, declared.input_oids, &sink, .argument);
    try sink.validateIfChanged();
    try err.wrap(pg.InitMaterializedSRF, .{ fcinfo, @as(pg.uint32, pg.MAT_SRF_USE_EXPECTED_DESC | pg.MAT_SRF_BLESS) });
    sink.store = result.setResult;
    sink.layout.descriptor = result.setDesc;
    try function.callChecked(void, callback, call_args);
    // A callback can run DDL after its last put, or return no rows at all.
    try sink.layout.validateCurrent(T, fcinfo, &sink.nested);
}
