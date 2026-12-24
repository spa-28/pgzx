const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const function = @import("function.zig");
const fmgr = @import("../fmgr.zig");
const err = @import("../err.zig");

pub const TriggerAction = enum { proceed, skip };

/// Invocation-local handle; do not retain/copy it or its values beyond callback
/// return. Reads copy into the executor's call context and survive later edits
/// and nested SPI. OLD and the executor's original NEW are never freed here.
pub const Trigger = struct {
    pub const Event = enum { insert, update, delete, truncate };
    pub const Timing = enum { before, after, instead };
    pub const Level = enum { row, statement };

    event: Event,
    timing: Timing,
    level: Level,
    _descriptor: pg.TupleDesc,
    _old: pg.HeapTuple,
    _new: pg.HeapTuple,
    _original_new: pg.HeapTuple,
    _destination: pg.MemoryContext,
    _generation: u64,

    /// OLD contains stored generated values, but never virtual ones.
    pub fn old(self: *Trigger, comptime T: type, column: c_int) !T {
        return self.read(T, column, .old);
    }

    /// BEFORE NEW cannot read generated columns, even as optional values.
    /// AFTER NEW can read stored generated values, but never virtual ones.
    pub fn new(self: *Trigger, comptime T: type, column: c_int) !T {
        return self.read(T, column, .new);
    }

    fn check(self: *Trigger) !void {
        if (self._generation != err.errorGeneration()) return error.PGErrorStack;
    }

    fn attribute(self: *Trigger, column: c_int) !struct { oid: pg.Oid, typmod: i32, generation: u8 } {
        var oid: pg.Oid = pg.InvalidOid;
        var typmod: i32 = -1;
        if (!pg.pgzx_tuple_attribute(self._descriptor, column, &oid, &typmod) or oid == pg.InvalidOid)
            return error.SqlTriggerColumn;
        return .{ .oid = oid, .typmod = typmod, .generation = pg.pgzx_tuple_generation(self._descriptor, column) };
    }

    fn read(self: *Trigger, comptime T: type, column: c_int, comptime source: enum { old, new }) !T {
        try self.check();
        const tuple = if (source == .old) self._old else self._new;
        if (self.level != .row or tuple == null) return error.SqlTriggerOperation;
        const attr = try self.attribute(column);
        // The raw slot may hold a stale value, not even a reliable NULL flag.
        if (attr.generation != 0 and (attr.generation != pg.ATTRIBUTE_GENERATED_STORED or
            (source == .new and self.timing != .after))) return error.SqlTriggerOperation;
        // Identity is checked before NULL or native tuple storage is touched.
        if (!try codec.accepts(T, attr.oid)) return error.SqlTypeMismatch;
        var nd: pg.NullableDatum = .{ .value = 0, .isnull = false };
        nd.value = try err.wrap(pg.pgzx_tuple_getattr, .{ tuple, self._descriptor, column, &nd.isnull });
        return codec.decode(T, nd, attr.oid, .{ .copy = self._destination });
    }

    /// Only BEFORE ROW INSERT/UPDATE may replace NEW. Values must have an exact
    /// codec type (including typed optionals for NULL); domains, typmods and
    /// generated targets are rejected rather than bypassing their constraints.
    /// PostgreSQL still enforces relation NOT NULL/CHECK constraints on the row.
    pub fn setNew(self: *Trigger, column: c_int, value: anytype) !void {
        try self.check();
        if (self.level != .row or self.timing != .before or
            (self.event != .insert and self.event != .update) or self._new == null)
            return error.SqlTriggerOperation;
        const attr = try self.attribute(column);
        if (attr.typmod >= 0 or attr.generation != 0) return error.SqlTypeMismatch;
        // PG15 declares mutable input arrays; later majors add const.
        var col = column;
        var nd = try codec.encode(@TypeOf(value), value, attr.oid, self._destination);
        const previous = pg.MemoryContextSwitchTo(self._destination);
        defer _ = pg.MemoryContextSwitchTo(previous);
        const replacement = try err.wrap(pg.heap_modify_tuple_by_cols, .{ self._new, self._descriptor, 1, &col, &nd.value, &nd.isnull });
        if (self._new != self._original_new) pg.heap_freetuple(self._new);
        self._new = replacement;
    }
};

/// Validate metadata only; does not instantiate the callback or native wrapper.
pub fn validate(comptime callback: anytype) void {
    const info = switch (@typeInfo(@TypeOf(callback))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: trigger requires a function callback"),
    };
    if (info.attrs.varargs or info.param_types.len != 1 or info.param_types[0] != *Trigger)
        @compileError("pgzx.sql: trigger callback requires exactly one *sql.Trigger parameter");
    const Return = info.return_type orelse @compileError("pgzx.sql: unresolved trigger result");
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    if (Result != TriggerAction) @compileError("pgzx.sql: trigger callback must return sql.TriggerAction or !sql.TriggerAction");
}

/// Export a data-change trigger callback. SQL declares RETURNS trigger with no
/// SQL arguments. AFTER/statement actions are ignored; .skip is a null tuple
/// pointer, never SQL NULL. No event triggers or transition table API.
pub inline fn trigger(comptime name: []const u8, comptime callback: anytype) void {
    comptime validate(callback);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const tuple = invoke(callback, fcinfo) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = false;
            return @intFromPtr(tuple);
        }
    };
    fmgr.PG_FUNCTION_INFO_V1(name);
    @export(&Wrapper.call, .{ .name = name });
}

pub fn invoke(comptime callback: anytype, fcinfo: pg.FunctionCallInfo) !pg.HeapTuple {
    comptime validate(callback);
    const S = struct {
        pub const inputs = .{};
        pub const allows_null_input = false;
    };
    const declared = try function.validateCall(S, fcinfo, false);
    defer declared.deinit();
    if (declared.result_oid != pg.TRIGGEROID) return error.SqlTypeMismatch;
    if (fcinfo.*.context == null or fcinfo.*.context.*.type != pg.T_TriggerData)
        return error.SqlTriggerContext;
    const data: *const pg.TriggerData = @ptrCast(@alignCast(fcinfo.*.context));
    if (data.tg_relation == null or data.tg_relation.*.rd_att == null) return error.SqlTriggerContext;
    const event: Trigger.Event = switch (data.tg_event & pg.TRIGGER_EVENT_OPMASK) {
        pg.TRIGGER_EVENT_INSERT => .insert,
        pg.TRIGGER_EVENT_UPDATE => .update,
        pg.TRIGGER_EVENT_DELETE => .delete,
        pg.TRIGGER_EVENT_TRUNCATE => .truncate,
        else => unreachable,
    };
    const timing: Trigger.Timing = switch (data.tg_event & pg.TRIGGER_EVENT_TIMINGMASK) {
        pg.TRIGGER_EVENT_BEFORE => .before,
        pg.TRIGGER_EVENT_AFTER => .after,
        pg.TRIGGER_EVENT_INSTEAD => .instead,
        else => return error.SqlTriggerContext,
    };
    const level: Trigger.Level = if (data.tg_event & pg.TRIGGER_EVENT_ROW != 0) .row else .statement;
    if ((event == .truncate and level == .row) or (timing == .instead and level == .statement))
        return error.SqlTriggerContext;
    var t = Trigger{
        .event = event,
        .timing = timing,
        .level = level,
        ._descriptor = data.tg_relation.*.rd_att,
        ._old = if (level == .row and (event == .update or event == .delete)) data.tg_trigtuple else null,
        ._new = if (level != .row) null else switch (event) {
            .insert => data.tg_trigtuple,
            .update => data.tg_newtuple,
            else => null,
        },
        ._original_new = null,
        ._destination = pg.CurrentMemoryContext,
        ._generation = err.errorGeneration(),
    };
    if (level == .row and ((event != .insert and t._old == null) or
        (event != .delete and t._new == null))) return error.SqlTriggerContext;
    t._original_new = t._new;
    const Return = @typeInfo(@TypeOf(callback)).@"fn".return_type.?;
    const action = if (@typeInfo(Return) == .error_union)
        @call(.no_suspend, callback, .{&t}) catch |e| {
            try t.check();
            return e;
        }
    else
        @call(.no_suspend, callback, .{&t});
    try t.check();
    if (level == .statement or timing == .after or action == .skip) {
        if (t._new != t._original_new) pg.heap_freetuple(t._new);
        return null;
    }
    return if (event == .delete) t._old else t._new;
}
