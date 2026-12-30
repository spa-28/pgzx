const std = @import("std");
const pg = @import("pgzx_pgsys");
const spi = @import("../spi.zig");
const mem = @import("../mem.zig");
const codec = @import("codec.zig");
const function = @import("function.zig");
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
    _data: *const pg.TriggerData,

    const TransitionNames = struct { old: ?[:0]const u8, new: ?[:0]const u8 };

    fn transitionNames(self: *const Trigger) !TransitionNames {
        const data = self._data;
        if (data.type != pg.T_TriggerData or data.tg_relation == null or
            data.tg_relation.*.rd_att == null or data.tg_trigger == null)
            return error.SqlTriggerContext;
        const metadata = data.tg_trigger.*;
        const old_name: ?[:0]const u8 = if (metadata.tgoldtable == null) null else std.mem.span(metadata.tgoldtable);
        const new_name: ?[:0]const u8 = if (metadata.tgnewtable == null) null else std.mem.span(metadata.tgnewtable);
        if ((old_name != null) != (data.tg_oldtable != null) or
            (new_name != null) != (data.tg_newtable != null)) return error.SqlTriggerContext;
        if (old_name != null or new_name != null) {
            if (data.tg_event & pg.TRIGGER_EVENT_TIMINGMASK != pg.TRIGGER_EVENT_AFTER or
                metadata.tgdeferrable or metadata.tginitdeferred) return error.SqlTriggerContext;
            const event = data.tg_event & pg.TRIGGER_EVENT_OPMASK;
            if (old_name) |name| {
                if (name.len == 0 or (event != pg.TRIGGER_EVENT_UPDATE and event != pg.TRIGGER_EVENT_DELETE))
                    return error.SqlTriggerContext;
            }
            if (new_name) |name| {
                if (name.len == 0 or (event != pg.TRIGGER_EVENT_INSERT and event != pg.TRIGGER_EVENT_UPDATE))
                    return error.SqlTriggerContext;
                if (old_name) |old_name_value| {
                    if (std.mem.eql(u8, old_name_value, name)) return error.SqlTriggerContext;
                }
            }
        }
        return .{ .old = old_name, .new = new_name };
    }

    /// Borrowed native alias, available only during this callback and only when
    /// its transition store exists. No REFERENCING means no alias, not a row set.
    pub fn oldTableName(self: *const Trigger) ?[]const u8 {
        self.check() catch return null;
        return (self.transitionNames() catch return null).old;
    }

    pub fn newTableName(self: *const Trigger) ?[]const u8 {
        self.check() catch return null;
        return (self.transitionNames() catch return null).new;
    }

    /// Register this invocation's native stores once in a new child SPI frame.
    /// Deinit readers before `defer pgzx.spi.finish()`; neither the session nor
    /// plans/cursors created in it may escape the callback. Nested ordinary
    /// sessions do not inherit registration and cannot use this handle.
    pub fn connectTransitions(self: *Trigger) !TransitionTables {
        try self.check();
        const names = try self.transitionNames();
        if (names.old == null and names.new == null) return error.SqlTriggerOperation;
        const session = try spi.connectTransitions(@constCast(self._data));
        errdefer spi.finish();
        var allocator = mem.MemoryContextAllocator.init(session.work, .{});
        var full_read = true;
        if (comptime pg.PG_VERSION_NUM >= 180000) {
            const desc = self._data.tg_relation.*.rd_att;
            var column: c_int = 1;
            var oid: pg.Oid = pg.InvalidOid;
            var typmod: i32 = -1;
            while (pg.pgzx_tuple_attribute(desc, column, &oid, &typmod)) : (column += 1) {
                if (oid == pg.InvalidOid) continue;
                if (pg.pgzx_tuple_generation(desc, column) == pg.ATTRIBUTE_GENERATED_VIRTUAL) {
                    full_read = false;
                    break;
                }
            }
        }
        return .{
            .session = session,
            ._old_statement = if (names.old) |name| try transitionStatement(name, allocator.allocator()) else null,
            ._new_statement = if (names.new) |name| try transitionStatement(name, allocator.allocator()) else null,
            ._full_read = full_read,
        };
    }

    fn transitionStatement(name: [:0]const u8, allocator: std.mem.Allocator) ![:0]const u8 {
        const quoted = try err.wrap(pg.quote_identifier, .{name.ptr});
        return std.fmt.allocPrintSentinel(allocator, "SELECT * FROM {s}", .{std.mem.span(quoted)}, 0);
    }

    pub const TransitionTables = struct {
        session: spi.Session,
        _old_statement: ?[:0]const u8,
        _new_statement: ?[:0]const u8,
        _full_read: bool,

        pub fn oldRows(self: TransitionTables, comptime T: type) !spi.RowsOf(T) {
            return self.readRows(T, self._old_statement);
        }

        pub fn newRows(self: TransitionTables, comptime T: type) !spi.RowsOf(T) {
            return self.readRows(T, self._new_statement);
        }

        fn readRows(self: TransitionTables, comptime T: type, statement: ?[:0]const u8) !spi.RowsOf(T) {
            const width = comptime transitionWidth(T);
            const query = statement orelse return error.SqlTriggerOperation;
            // Virtual columns are not stored in these tuples. Explicit safe
            // projections remain available through session.query[Typed].
            if (!self._full_read) return error.SqlTriggerOperation;
            // queryTyped checks the frame before dereferencing session-owned SQL.
            var rows = try self.session.queryTyped(T, query, .{});
            errdefer rows.deinit();
            const table = rows.rows.spi_frame.tuptable orelse return error.SqlTypeMismatch;
            const desc = table.*.tupdesc;
            var oid: pg.Oid = pg.InvalidOid;
            var typmod: i32 = -1;
            if (desc == null or pg.pgzx_tuple_attribute(desc, @intCast(width + 1), &oid, &typmod))
                return error.SqlTypeMismatch;
            if (comptime codec.describe(T) != null) {
                try transitionColumn(T, desc, 1);
            } else {
                inline for (@typeInfo(T).@"struct".field_types, 1..) |Field, column|
                    try transitionColumn(Field, desc, column);
            }
            return rows;
        }
    };

    fn transitionWidth(comptime T: type) usize {
        // Scalar wrappers (including named composites) are structs as well.
        if (codec.describe(T)) |d| {
            if (d.kind == .void_result) @compileError("pgzx.sql: transition row cannot be void");
            return 1;
        }
        const info = @typeInfo(T);
        if (info != .@"struct" or info.@"struct".is_tuple or info.@"struct".field_names.len == 0)
            @compileError("pgzx.sql: transition row must be a scalar or named row struct");
        for (info.@"struct".field_names, info.@"struct".field_types, info.@"struct".field_attrs) |name, Field, attrs| {
            const d = codec.describe(Field) orelse @compileError("pgzx.sql: unsupported transition field: " ++ name);
            if (d.kind == .void_result or attrs.@"comptime")
                @compileError("pgzx.sql: invalid transition field: " ++ name);
        }
        return info.@"struct".field_names.len;
    }

    fn transitionColumn(comptime T: type, desc: pg.TupleDesc, column: c_int) !void {
        var oid: pg.Oid = pg.InvalidOid;
        var typmod: i32 = -1;
        if (!pg.pgzx_tuple_attribute(desc, column, &oid, &typmod) or oid == pg.InvalidOid or
            !try codec.accepts(T, oid)) return error.SqlTypeMismatch;
    }

    /// OLD contains stored generated values, but never virtual ones.
    pub fn old(self: *Trigger, comptime T: type, column: c_int) !T {
        return self.read(T, column, .old);
    }

    /// BEFORE NEW cannot read generated columns, even as optional values.
    /// AFTER NEW can read stored generated values, but never virtual ones.
    pub fn new(self: *Trigger, comptime T: type, column: c_int) !T {
        return self.read(T, column, .new);
    }

    fn check(self: *const Trigger) !void {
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
/// pointer, never SQL NULL. Event triggers use the separate event trigger API.
pub inline fn trigger(comptime name: []const u8, comptime callback: anytype) void {
    comptime validate(callback);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const tuple = invoke(callback, fcinfo) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = false;
            return @intFromPtr(tuple);
        }
    };
    function.exportCallback(name, &Wrapper.call);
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
        ._data = data,
    };
    if (level == .row and ((event != .insert and t._old == null) or
        (event != .delete and t._new == null))) return error.SqlTriggerContext;
    t._original_new = t._new;
    const action = try function.callChecked(TriggerAction, callback, .{&t});
    if (level == .statement or timing == .after or action == .skip) {
        if (t._new != t._original_new) pg.heap_freetuple(t._new);
        return null;
    }
    return if (event == .delete) t._old else t._new;
}
