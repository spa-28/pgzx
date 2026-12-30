const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const function = @import("function.zig");
const set = @import("set.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");

/// A NULL row is a row, not end-of-stream.
pub fn StreamStep(comptime T: type) type {
    return union(enum) {
        row: T,
        done,
        pub const Row = T;
    };
}

fn payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}

/// Reflect concrete signatures only; factory, next, deinit and codec bodies
/// are not needed to describe a stream (including for SQL generation).
pub fn signature(comptime factory: anytype) type {
    const Inputs = function.inputSignature(factory, null);
    const info = @typeInfo(@TypeOf(factory)).@"fn";
    if (info.is_generic) @compileError("pgzx.sql: stream factory must be concrete");
    const StateType = payload(info.return_type orelse @compileError("pgzx.sql: unresolved stream factory result"));
    if (@typeInfo(StateType) != .@"struct") @compileError("pgzx.sql: stream factory must return a state struct or !State");
    if (!@hasDecl(StateType, "next")) @compileError("pgzx.sql: stream state requires public next(*State)");
    const next = switch (@typeInfo(@TypeOf(StateType.next))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: stream next must be a function"),
    };
    if (next.is_generic or next.attrs.varargs or next.param_types.len != 1 or next.param_types[0] != *StateType)
        @compileError("pgzx.sql: stream next must be concrete next(*State)");
    const Step = payload(next.return_type orelse @compileError("pgzx.sql: unresolved stream next result"));
    if (@typeInfo(Step) != .@"union" or !@hasDecl(Step, "Row") or @TypeOf(Step.Row) != type)
        @compileError("pgzx.sql: stream next must return StreamStep(Row) or !StreamStep(Row)");
    if (Step != StreamStep(Step.Row)) @compileError("pgzx.sql: stream next must return exact StreamStep(Row)");
    if (@hasDecl(StateType, "deinit")) {
        const close = switch (@typeInfo(@TypeOf(StateType.deinit))) {
            .@"fn" => |f| f,
            else => @compileError("pgzx.sql: stream deinit must be a function"),
        };
        if (close.is_generic or close.attrs.varargs or close.param_types.len != 1 or close.param_types[0] != *StateType or close.return_type != void)
            @compileError("pgzx.sql: stream deinit must be concrete deinit(*State) void");
    }
    const descriptors = set.columns(Step.Row);
    _ = descriptors; // Force output validation now, not only when accessed.
    return struct {
        pub const State = StateType;
        pub const Row = Step.Row;
        pub const inputs = Inputs.inputs;
        pub const allows_null_input = Inputs.allows_null_input;
        pub const outputs = set.columns(Row);
        pub const column_names: ?[]const []const u8 = if (codec.describe(Row) == null) @typeInfo(Row).@"struct".field_names else null;
    };
}

/// Export a native ValuePerCall SRF. Handwritten SQL remains authoritative.
/// Factory arguments are copied into the stream context. FunctionCallInfo is
/// injected only for that factory call and must not be retained. next runs in
/// per-call memory; only state/input storage survives to the following request.
/// deinit runs once at context reset, even after LIMIT or ERROR: it must not
/// perform SQL, raise backend ERROR, or depend on deleted child contexts.
pub inline fn streamFunction(comptime name: []const u8, comptime factory: anytype) void {
    _ = signature(factory);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            return invoke(factory, fcinfo) catch |e| function.raiseSql(e);
        }
    };
    function.exportCallback(name, &Wrapper.call);
}

// Physical result representation is determined by pg_proc and the native call
// descriptor, not by the number of Zig fields or expectedDesc alone.
const Layout = struct {
    result_oid: pg.Oid,
    descriptor: pg.TupleDesc,
    expanded: bool,
    tuple: bool,

    fn checkDescriptor(self: Layout, comptime T: type, desc: pg.TupleDesc) !void {
        const E = comptime set.expandedType(T);
        if (comptime E != void) {
            if (self.expanded) return set.validateDescriptor(E.RowType, desc);
        }
        if (self.tuple or desc != null) try set.validateDescriptor(T, desc);
    }

    fn validate(self: Layout, comptime T: type) !void {
        const E = comptime set.expandedType(T);
        if (comptime E != void) {
            if (self.expanded and self.result_oid != try codec.resolve(E)) return error.SqlTypeMismatch;
        }
        if (comptime codec.describe(T)) |d| {
            if (self.result_oid != try d.resolve()) return error.SqlTypeMismatch;
        } else if (!self.tuple) {
            const columns = comptime set.columns(T);
            if (columns.len != 1 or self.result_oid != try columns[0].resolve()) return error.SqlTypeMismatch;
        }
        // Compare current nested identities with the held physical OIDs, even
        // for NULL and before touching borrowed fields.
        try self.checkDescriptor(T, self.descriptor);
    }

    fn forCall(comptime T: type, fcinfo: pg.FunctionCallInfo, result_oid: pg.Oid) !Layout {
        var desc: pg.TupleDesc = null;
        const kind = try err.wrap(pg.get_call_result_type, .{ fcinfo, @as([*c]pg.Oid, null), &desc });
        var layout = Layout{ .result_oid = result_oid, .descriptor = desc, .expanded = false, .tuple = false };
        const E = comptime set.expandedType(T);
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

fn Frame(comptime factory: anytype) type {
    const S = signature(factory);
    const T = S.Row;
    return struct {
        state: S.State,
        layout: Layout,
        nested: codec.NestedOids(T),
        reset: pg.MemoryContextCallback,

        fn initState(self: *@This(), multi: pg.MemoryContext, call_args: anytype) !void {
            const result = @call(.no_suspend, factory, call_args);
            self.state = if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
            // Even fallback state returned after a caught ERROR needs one reset.
            self.reset = .{ .func = onReset, .arg = self };
            pg.MemoryContextRegisterResetCallback(multi, &self.reset);
        }

        fn validateCurrent(self: *const @This(), fcinfo: pg.FunctionCallInfo) !void {
            try self.layout.validate(T);
            try self.nested.validate();
            // A positional row has no named codec for its SQL result type.
            // Recheck the native descriptor in per-call memory after callbacks.
            if (self.layout.tuple and self.layout.result_oid != pg.RECORDOID)
                _ = try Layout.forCall(T, fcinfo, self.layout.result_oid);
        }

        fn encodeField(self: *const @This(), fcinfo: pg.FunctionCallInfo, value: anytype, oid: pg.Oid, destination: pg.MemoryContext) !pg.NullableDatum {
            const F = @TypeOf(value);
            const nd = try codec.encode(F, value, oid, destination);
            // A hook can change an earlier column, even on the last row (LIMIT 1).
            if (comptime codec.hasCustomEncoder(F)) try self.validateCurrent(fcinfo);
            return nd;
        }

        fn encode(self: *const @This(), row: T, destination: pg.MemoryContext, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
            if (comptime codec.describe(T) != null)
                return self.encodeField(fcinfo, row, self.layout.result_oid, destination);
            const info = @typeInfo(T).@"struct";
            if (comptime info.field_names.len == 1) {
                if (!self.layout.tuple) return self.encodeField(fcinfo, @field(row, info.field_names[0]), self.layout.result_oid, destination);
            }
            const desc = self.layout.descriptor;
            var values: [info.field_names.len]pg.Datum = undefined;
            var nulls: [info.field_names.len]bool = undefined;
            inline for (info.field_names, 0..) |name, i| {
                const nd = try self.encodeField(fcinfo, @field(row, name), try set.columnOid(desc, @intCast(i + 1)), destination);
                values[i] = nd.value;
                nulls[i] = nd.isnull;
            }
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            return .{ .value = try err.wrap(pg.pgzx_tuple_form, .{ desc, &values, &nulls }), .isnull = false };
        }

        fn onReset(data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            // PostgreSQL removes the callback before running it. No explicit
            // end/deletion here: native SRF shutdown owns that protocol.
            if (@hasDecl(S.State, "deinit")) self.state.deinit();
        }
    };
}

pub fn invoke(comptime factory: anytype, fcinfo: pg.FunctionCallInfo) !pg.Datum {
    const S = signature(factory);
    const destination = pg.CurrentMemoryContext;
    const declared = try function.validateCall(S, fcinfo, true);
    defer declared.deinit();
    if (!pg.pgzx_stream_check(fcinfo)) return error.SqlSetContext;
    const layout = try Layout.forCall(S.Row, fcinfo, declared.result_oid);

    var stored: ?*anyopaque = null;
    const multi = try err.wrap(pg.pgzx_stream_init, .{ fcinfo, &stored });
    const F = Frame(factory);
    const frame: *F = if (stored) |ptr| @ptrCast(@alignCast(ptr)) else first: {
        var bound = mem.MemoryContextAllocator.init(multi, .{});
        const frame = (try function.allocState(F, &bound)).ptr;
        // Restore the caller before next, encoding, or native end (which can
        // delete multi). Never install a defer that restores a deleted context.
        const old = pg.MemoryContextSwitchTo(multi);
        defer _ = pg.MemoryContextSwitchTo(old);
        frame.layout = layout;
        if (layout.descriptor != null) frame.layout.descriptor = try err.wrap(pg.pgzx_tuple_copy, .{layout.descriptor});
        // Cold checks precede payload decoding as well as factory entry.
        try frame.layout.validate(S.Row);
        frame.nested = try codec.NestedOids(S.Row).capture();
        const call_args = try function.decodeArguments(factory, fcinfo, declared.input_oids, {}, .{ .copy = multi });
        try function.callChecked(void, F.initState, .{ frame, multi, call_args });
        try err.wrap(pg.pgzx_stream_store, .{ fcinfo, frame });
        break :first frame;
    };
    if (frame.layout.result_oid != layout.result_oid or frame.layout.expanded != layout.expanded or frame.layout.tuple != layout.tuple)
        return error.SqlTypeMismatch;
    // The factory (and later requests) may have changed catalog identities.
    try frame.validateCurrent(fcinfo);
    const step = try function.callChecked(StreamStep(S.Row), S.State.next, .{&frame.state});
    try frame.validateCurrent(fcinfo);
    switch (step) {
        .row => |value| {
            const nd = try frame.encode(value, destination, fcinfo);
            fcinfo.*.isnull = nd.isnull;
            try err.wrap(pg.pgzx_stream_step, .{ fcinfo, false });
            return if (nd.isnull) 0 else nd.value;
        },
        .done => {
            fcinfo.*.isnull = true;
            try err.wrap(pg.pgzx_stream_step, .{ fcinfo, true });
            return 0;
        },
    }
}
