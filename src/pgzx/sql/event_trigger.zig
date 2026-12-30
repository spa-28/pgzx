const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const array = @import("array.zig");
const function = @import("function.zig");
const err = @import("../err.zig");
const spi = @import("../spi.zig");

/// Invocation-local metadata. The native parse tree (including child nodes) is
/// borrowed, version-dependent and must not be modified or retained. Release
/// method iterators before finishing the caller-owned SPI session.
pub const EventTrigger = struct {
    pub const Event = enum { ddl_command_start, ddl_command_end, sql_drop, table_rewrite, login };

    event: Event,
    tag: []const u8,
    command_tag: pg.CommandTag,
    parse_tree: ?*const pg.Node,
    _generation: u64,

    pub const Command = struct {
        classid: ?codec.Oid,
        objid: ?codec.Oid,
        objsubid: ?i32,
        command_tag: []const u8,
        object_type: []const u8,
        schema_name: ?[]const u8,
        object_identity: ?[]const u8,
        in_extension: bool,
    };

    pub const DroppedObject = struct {
        classid: codec.Oid,
        objid: codec.Oid,
        objsubid: i32,
        original: bool,
        normal: bool,
        is_temporary: bool,
        object_type: []const u8,
        schema_name: ?[]const u8,
        object_name: ?[]const u8,
        object_identity: ?[]const u8,
        address_names: ?array.Array([]const u8),
        address_args: ?array.Array([]const u8),
    };

    pub const Rewrite = struct {
        pub const Reason = enum(u32) {
            alter_persistence = pg.AT_REWRITE_ALTER_PERSISTENCE,
            default_val = pg.AT_REWRITE_DEFAULT_VAL,
            column_rewrite = pg.AT_REWRITE_COLUMN_REWRITE,
            access_method = pg.AT_REWRITE_ACCESS_METHOD,
        };

        table_oid: codec.Oid,
        reasons: u32,

        pub fn has(self: Rewrite, reason: Reason) bool {
            return self.reasons & @backingInt(reason) != 0;
        }
    };

    fn check(self: *const EventTrigger) !void {
        if (self._generation != err.errorGeneration()) return error.PGErrorStack;
    }

    fn phase(self: *const EventTrigger, expected: Event) !void {
        try self.check();
        if (self.event != expected) return error.SqlEventTriggerPhase;
    }

    /// Owned copies in the supplied session's destination context, not a hidden
    /// session or a promise of streaming PostgreSQL's internal SRF execution.
    pub fn commands(self: *const EventTrigger, session: spi.Session) !spi.RowsOf(Command) {
        try self.phase(.ddl_command_end);
        return session.queryTyped(Command, "SELECT classid,objid,objsubid,command_tag,object_type,schema_name,object_identity,in_extension " ++
            "FROM pg_catalog.pg_event_trigger_ddl_commands()", .{});
    }

    pub fn droppedObjects(self: *const EventTrigger, session: spi.Session) !spi.RowsOf(DroppedObject) {
        try self.phase(.sql_drop);
        return session.queryTyped(DroppedObject, "SELECT classid,objid,objsubid,original,normal,is_temporary,object_type,schema_name,object_name," ++
            "object_identity,address_names,address_args FROM pg_catalog.pg_event_trigger_dropped_objects()", .{});
    }

    pub fn rewrite(self: *const EventTrigger, session: spi.Session) !Rewrite {
        try self.phase(.table_rewrite);
        const Row = struct { table_oid: codec.Oid, reasons: i32 };
        var rows = try session.queryTyped(Row, "SELECT pg_catalog.pg_event_trigger_table_rewrite_oid(),pg_catalog.pg_event_trigger_table_rewrite_reason()", .{});
        defer rows.deinit();
        const row = (try rows.next()) orelse return error.SqlEventTriggerPhase;
        if (row.table_oid.value == pg.InvalidOid or row.reasons < 0 or try rows.next() != null)
            return error.SqlEventTriggerPhase;
        return .{ .table_oid = row.table_oid, .reasons = @intCast(row.reasons) };
    }
};

/// Metadata only: never instantiate callback bodies or native backend calls.
pub fn validate(comptime callback: anytype) void {
    const info = switch (@typeInfo(@TypeOf(callback))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: event trigger requires a function callback"),
    };
    if (info.is_generic or info.attrs.varargs or info.param_types.len != 1 or info.param_types[0] != *const EventTrigger)
        @compileError("pgzx.sql: event trigger callback requires exactly one *const sql.EventTrigger parameter");
    const Return = info.return_type orelse @compileError("pgzx.sql: unresolved event trigger result");
    const Result = if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    if (Result != void) @compileError("pgzx.sql: event trigger callback must return void or !void");
}

/// Export only a V1 function, not a database-wide binding. SQL must declare
/// zero arguments and RETURNS event_trigger; activation is always explicit.
pub inline fn eventTrigger(comptime symbol: []const u8, comptime callback: anytype) void {
    comptime validate(callback);
    const Wrapper = struct {
        fn call(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            invoke(callback, fcinfo) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = true;
            return 0;
        }
    };
    function.exportCallback(symbol, &Wrapper.call);
}

pub fn invoke(comptime callback: anytype, fcinfo: pg.FunctionCallInfo) !void {
    comptime validate(callback);
    const generation = err.errorGeneration();
    const S = struct {
        pub const inputs = .{};
        pub const allows_null_input = false;
    };
    const declared = try function.validateCall(S, fcinfo, false);
    defer declared.deinit();
    if (declared.result_oid != pg.EVENT_TRIGGEROID or fcinfo.*.flinfo.*.fn_nargs != 0)
        return error.SqlTypeMismatch;
    if (fcinfo.*.context == null or fcinfo.*.context.*.type != pg.T_EventTriggerData)
        return error.SqlEventTriggerContext;
    const data: *const pg.EventTriggerData = @ptrCast(@alignCast(fcinfo.*.context));
    if (data.event == null) return error.SqlEventTriggerContext;
    const event = std.meta.stringToEnum(EventTrigger.Event, std.mem.span(data.event)) orelse
        return error.SqlEventTriggerContext;
    if (!pg.pgzx_command_tag_valid(data.tag)) return error.SqlEventTriggerContext;
    if (comptime pg.PG_VERSION_NUM >= 170000) {
        if ((event == .login) != (data.tag == pg.CMDTAG_LOGIN)) return error.SqlEventTriggerContext;
    } else if (event == .login) return error.SqlEventTriggerContext;
    if (event == .login and data.parsetree != null) return error.SqlEventTriggerContext;
    const e = EventTrigger{
        .event = event,
        .tag = std.mem.span(try err.wrap(pg.GetCommandTagName, .{data.tag})),
        .command_tag = data.tag,
        .parse_tree = data.parsetree,
        ._generation = generation,
    };
    try e.check();
    try function.callChecked(void, callback, .{&e});
}
