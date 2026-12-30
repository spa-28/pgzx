const std = @import("std");
const z = @import("pgzx");
const sql = z.sql;
const ddl = sql.ddl;
const config = @import("fixture");
fn backend() void {
    if (config.poison) @compileError("generator analyzed callback or codec body");
}
const Mood = sql.Enum(.{ .extension = config.name, .name = "mood" }, enum { sad, ok, @"it's\\ok" });
const Row = sql.Composite(.{ .extension = config.name, .name = "fix5_row" }, struct { mood: Mood, moods: sql.Array(Mood), builtin_text: []const u8, builtin_uuid: sql.Uuid });
const Nested = sql.Composite(.{ .extension = config.name, .name = "nested" }, struct { row: Row, token: Token });
const Codec = struct {
    pub const Value = i32;
    pub const storage: sql.StorageLayout = .{ .length = 4, .alignment = .int };
    pub fn parse(text: []const u8) !Value {
        backend();
        return std.fmt.parseInt(i32, text, 10);
    }
    pub fn format(value: Value) ![:0]const u8 {
        backend();
        return std.fmt.allocPrintSentinel(z.mem.PGCurrentContextAllocator, "{d}", .{value}, 0);
    }
    pub fn encode(value: Value) ![]const u8 {
        backend();
        const bits: u32 = @bitCast(value);
        return z.mem.PGCurrentContextAllocator.dupe(u8, &.{ @truncate(bits >> 24), @truncate(bits >> 16), @truncate(bits >> 8), @truncate(bits) });
    }
    pub fn decode(bytes: []const u8) !Value {
        backend();
        var bits: u32 = 0;
        for (bytes) |b| bits = (bits << 8) | b;
        return @bitCast(bits);
    }
};
const Token = sql.Custom(.{ .extension = config.name, .name = "token" }, Codec);
fn echo(value: Mood) Mood {
    backend();
    return value;
}
fn integer(value: i32) i32 {
    backend();
    return value;
}
fn array(value: sql.Array(Mood)) sql.Array(Mood) {
    backend();
    return value;
}
fn nested(value: Nested) Nested {
    backend();
    return value;
}
fn mismatch(state: i64, value: i32) i64 {
    backend();
    return state + value;
}
fn empty(state: i64) i64 {
    backend();
    return state + 1;
}
fn match(state: i64, value: i64) i64 {
    backend();
    return state + value;
}
fn final(state: ?i64) ?i64 {
    backend();
    return state;
}
fn series(out: *sql.SetOf(i32), n: i32) !void {
    backend();
    var i: i32 = 0;
    while (i < n) : (i += 1) try out.put(i);
}
const StreamSeries = struct {
    current: i32 = 0,
    limit: i32,
    pub fn next(self: *@This()) !sql.StreamStep(i32) {
        backend();
        if (self.current >= self.limit) return .done;
        defer self.current += 1;
        return .{ .row = self.current };
    }
    pub fn deinit(self: *@This()) void {
        backend();
        self.limit = 0;
    }
};
fn streamSeries(_: z.pg.FunctionCallInfo, n: i32) !StreamSeries {
    backend();
    return .{ .limit = n };
}
const StreamTable = struct {
    mood: Mood,
    emitted: bool = false,
    pub fn next(self: *@This()) sql.StreamStep(struct { number: i32, mood: Mood, @"odd\"field": ?i32 }) {
        backend();
        if (self.emitted) return .done;
        self.emitted = true;
        return .{ .row = .{ .number = 7, .mood = self.mood, .@"odd\"field" = null } };
    }
};
fn streamTable(mood: Mood) StreamTable {
    backend();
    return .{ .mood = mood };
}
const StreamNamed = struct {
    value: ?Row,
    pub fn next(self: *@This()) sql.StreamStep(Row) {
        backend();
        const value = self.value orelse return .done;
        self.value = null;
        return .{ .row = value };
    }
};
fn streamNamed(value: Row) StreamNamed {
    backend();
    return .{ .value = value };
}
fn parallelStep(s: ?i64, x: ?i32) ?i64 {
    backend();
    return if (x) |n| (s orelse 0) + n else s;
}
fn parallelCombine(a: ?i64, b: ?i64) ?i64 {
    backend();
    return if (b) |n| (a orelse 0) + n else a;
}
const sum_parts = .{
    .step = .{ .symbol = "int84pl", .func = parallelStep },
    .combine = .{ .symbol = "int8pl", .func = parallelCombine },
    .final = .{ .symbol = "demo_parallel_final", .func = final },
};
fn referenceStep(s: ?[]const u8, x: ?i32) !?[]const u8 {
    backend();
    const n = x orelse return s;
    const previous = if (s) |v| try std.fmt.parseInt(i64, v, 10) else 0;
    return try std.fmt.allocPrint(z.mem.PGCurrentContextAllocator, "{d}", .{previous + n});
}
fn referenceCombine(a: ?[]const u8, b: ?[]const u8) !?[]const u8 {
    backend();
    const right = b orelse return a;
    const left = if (a) |v| try std.fmt.parseInt(i64, v, 10) else 0;
    return try std.fmt.allocPrint(z.mem.PGCurrentContextAllocator, "{d}", .{left + try std.fmt.parseInt(i64, right, 10)});
}
fn referenceFinal(s: ?[]const u8) !?i64 {
    backend();
    return if (s) |v| try std.fmt.parseInt(i64, v, 10) else null;
}
const reference_parts = .{
    .step = .{ .symbol = "demo_reference_step", .func = referenceStep },
    .combine = .{ .symbol = "demo_reference_combine", .func = referenceCombine },
    .final = .{ .symbol = "demo_reference_final", .func = referenceFinal },
};
const Payload = struct { total: i64, bytes: []const u8, transported: bool = false };
const Managed = sql.AggregateState(Payload);
const payload_size = 32768;
const marker = "PGZX4B01";
var restored: i64 = 0;
var merged_transport: i64 = 0;
fn checkPayload(bytes: []const u8) !void {
    backend();
    if (bytes.len != payload_size) return error.BadTransport;
    for (bytes) |b| if (b != 0x5a) return error.BadTransport;
}
fn checkMemory(fcinfo: z.pg.FunctionCallInfo) !void {
    backend();
    // HashAggregate shares its memory across all 13 nonempty keys. Allow
    // their 32 KiB buffers, but not a fresh buffer per input row.
    const agg: *z.pg.AggState = @ptrCast(@alignCast(fcinfo.*.context));
    const context = agg.curaggcontext.*.ecxt_per_tuple_memory;
    const extra: usize = if (agg.curaggcontext == agg.hashcontext) 12 * payload_size else 0;
    if (z.pg.MemoryContextMemAllocated(context, true) > 131072 + extra) return error.AggregateMemoryGrowth;
}
fn managedStep(s: *Managed, x: ?i32, fcinfo: z.pg.FunctionCallInfo) !void {
    backend();
    const n = x orelse return;
    if (s.value) |*v| {
        if (v.bytes.len != payload_size or v.bytes[0] != 0x5a or v.bytes[payload_size - 1] != 0x5a) return error.BadTransport;
        v.total += n;
    } else {
        const bytes = try s.allocator().alloc(u8, payload_size);
        @memset(bytes, 0x5a);
        s.value = .{ .total = n, .bytes = bytes };
    }
    try checkMemory(fcinfo);
}
fn managedCombine(s: *Managed, right: ?*const Payload, fcinfo: z.pg.FunctionCallInfo) !void {
    backend();
    const r = right orelse return;
    try checkPayload(r.bytes);
    if (r.transported) merged_transport += 1;
    if (s.value) |*v| {
        try checkPayload(v.bytes);
        v.total += r.total;
    } else {
        // The restored right payload is borrowed from a short-lived call.
        const owned = try s.allocator().dupe(u8, r.bytes);
        s.value = .{ .total = r.total, .bytes = owned };
    }
    try checkMemory(fcinfo);
}
fn managedFinal(s: ?*const Payload) !?i64 {
    backend();
    const v = s orelse return null;
    try checkPayload(v.bytes);
    return v.total;
}
fn managedSerial(s: *const Payload) ![]const u8 {
    backend();
    try checkPayload(s.bytes);
    const bytes = try z.mem.PGCurrentContextAllocator.alloc(u8, marker.len + 8 + payload_size);
    @memcpy(bytes[0..marker.len], marker);
    const bits: u64 = @bitCast(s.total);
    for (0..8) |i| bytes[marker.len + i] = @truncate(bits >> @as(u6, @intCast(i * 8)));
    @memcpy(bytes[marker.len + 8 ..], s.bytes);
    return bytes;
}
fn managedDeserial(bytes: []const u8) !Payload {
    backend();
    if (bytes.len != marker.len + 8 + payload_size or !std.mem.eql(u8, bytes[0..marker.len], marker)) return error.BadTransport;
    const payload = bytes[marker.len + 8 ..];
    try checkPayload(payload);
    var bits: u64 = 0;
    for (0..8) |i| bits |= @as(u64, bytes[marker.len + i]) << @as(u6, @intCast(i * 8));
    restored += 1;
    return .{ .total = @bitCast(bits), .bytes = payload, .transported = true };
}
fn transportReceipt() bool {
    backend();
    return restored > 0 and merged_transport > 0;
}
const managed_parts = .{
    .step = .{ .symbol = "demo_managed_step", .func = managedStep },
    .combine = .{ .symbol = "demo_managed_combine", .func = managedCombine },
    .final = .{ .symbol = "demo_managed_final", .func = managedFinal },
    .serial = .{ .symbol = "demo_managed_serial", .func = managedSerial },
    .deserial = .{ .symbol = "demo_managed_deserial", .func = managedDeserial },
};
// Unlike managedStep/checkMemory above these callbacks support WindowAgg too.
const WindowTotal = struct { sum: i64 = 0, count: usize = 0 };
const WindowState = sql.AggregateState(WindowTotal);
fn windowEnter(s: *WindowState, x: ?i32) void {
    backend();
    if (s.value == null) s.value = .{};
    if (x) |n| {
        s.value.?.sum += n;
        s.value.?.count += 1;
    }
}
fn windowLeave(s: *WindowState, x: ?i32) sql.Inverse(void) {
    backend();
    if (x) |n| {
        s.value.?.sum -= n;
        s.value.?.count -= 1;
    }
    return .applied;
}
fn windowFinal(s: ?*const WindowTotal) ?i64 {
    backend();
    const value = s orelse return null;
    return if (value.count == 0) null else value.sum;
}
const window_parts = .{
    .plain = .{
        // Real pg_catalog.int84mi(bigint,integer) subtracts instead of adding.
        .step = .{ .symbol = "int84mi", .func = parallelStep },
        .combine = .{ .symbol = "demo_window_combine", .func = parallelCombine },
        .final = .{ .symbol = "demo_window_final", .func = final },
    },
    .moving = .{
        .step = .{ .symbol = "demo_window_enter", .func = windowEnter },
        .inverse = .{ .symbol = "demo_window_leave", .func = windowLeave },
        .final = .{ .symbol = "demo_window_result", .func = windowFinal },
    },
};
// Backend-local instrumentation belongs only to a separate UNSAFE aggregate.
var window_inverse_calls: i64 = 0;
fn countedLeave(s: *WindowState, x: ?i32) sql.Inverse(void) {
    backend();
    window_inverse_calls += 1;
    return windowLeave(s, x);
}
fn inverseCalls() i64 {
    backend();
    return window_inverse_calls;
}
const counted_window_parts = .{
    .plain = .{
        .step = .{ .symbol = "demo_counted_step", .func = parallelStep },
        .final = .{ .symbol = "demo_counted_final", .func = final },
    },
    .moving = .{
        .step = .{ .symbol = "demo_counted_enter", .func = windowEnter },
        .inverse = .{ .symbol = "demo_counted_leave", .func = countedLeave },
        .final = .{ .symbol = "demo_counted_result", .func = windowFinal },
    },
};
// Bounded backend-local test receipts: never retain an event, tree or SPI handle.
const EventReceipt = struct {
    start: i64 = 0,
    end: i64 = 0,
    drop: i64 = 0,
    rewrite: i64 = 0,
    in_extension: i64 = 0,
    rewrite_oid: sql.Oid = .{ .value = 0 },
};
var event_receipt: EventReceipt = .{};
var event_armed = false;
fn eventArm(enabled: bool) void {
    backend();
    event_receipt = .{};
    event_armed = enabled;
}
fn eventCount(which: i32) i64 {
    backend();
    return switch (which) {
        0 => event_receipt.start,
        1 => event_receipt.end,
        2 => event_receipt.drop,
        3 => event_receipt.rewrite,
        4 => event_receipt.in_extension,
        5 => @intCast(event_receipt.rewrite_oid.value),
        else => -1,
    };
}
fn demoEvent(e: *const sql.EventTrigger) !void {
    backend();
    if (!event_armed) return;
    if (e.parse_tree == null or event_receipt.start + event_receipt.end + event_receipt.drop + event_receipt.rewrite >= 100)
        return error.InvalidDemoEvent;
    const tag = switch (e.command_tag) {
        z.pg.CMDTAG_CREATE_TABLE => "CREATE TABLE",
        z.pg.CMDTAG_ALTER_TABLE => "ALTER TABLE",
        z.pg.CMDTAG_CREATE_TYPE => "CREATE TYPE",
        z.pg.CMDTAG_DROP_TABLE => "DROP TABLE",
        else => return error.UnfilteredDemoEvent,
    };
    if (!std.mem.eql(u8, e.tag, tag)) return error.InvalidDemoTag;
    switch (e.event) {
        .ddl_command_start => event_receipt.start += 1,
        .ddl_command_end => {
            const session = try z.spi.connect();
            defer z.spi.finish();
            var rows = try e.commands(session);
            defer rows.deinit();
            while (try rows.next()) |command| {
                if (command.in_extension) {
                    if (!std.mem.eql(u8, command.command_tag, "CREATE TYPE") or
                        !std.mem.eql(u8, command.object_type, "type") or
                        command.classid == null or command.classid.?.value != z.pg.TypeRelationId or
                        command.objid == null or command.objid.?.value == 0 or command.objsubid != 0 or
                        command.schema_name == null or command.object_identity == null)
                        return error.InvalidExtensionCommand;
                    event_receipt.in_extension += 1;
                }
            }
            event_receipt.end += 1;
        },
        .sql_drop => {
            const session = try z.spi.connect();
            defer z.spi.finish();
            var rows = try e.droppedObjects(session);
            defer rows.deinit();
            var original = false;
            while (try rows.next()) |object| {
                if (object.original and std.mem.eql(u8, object.object_type, "table") and
                    object.object_name != null and std.mem.eql(u8, object.object_name.?, "sql4d_event")) original = true;
            }
            if (!original) return error.MissingDroppedDemoTable;
            event_receipt.drop += 1;
        },
        .table_rewrite => {
            const session = try z.spi.connect();
            defer z.spi.finish();
            const rewrite = try e.rewrite(session);
            if (!rewrite.has(.column_rewrite)) return error.MissingDemoRewriteReason;
            event_receipt.rewrite_oid = rewrite.table_oid;
            event_receipt.rewrite += 1;
        },
        .login => return error.UnexpectedDemoLogin,
    }
}
fn unboundEvent(_: *const sql.EventTrigger) !void {
    backend();
    return error.FunctionOnlyHandlerActivated;
}
var login_seen = false;
fn loginEvent(e: *const sql.EventTrigger) !void {
    backend();
    if (comptime z.pg.PG_VERSION_NUM >= 170000) {
        if (e.event != .login or !std.mem.eql(u8, e.tag, "LOGIN") or
            e.command_tag != z.pg.CMDTAG_LOGIN or e.parse_tree != null) return error.InvalidDemoLogin;
        // LOGIN must not write, query authentication data, or retain native data.
        login_seen = true;
    } else return error.UnsupportedDemoLogin;
}
fn loginSeen() bool {
    backend();
    return login_seen;
}
const DemoEvent = ddl.eventTrigger("demo_event", "demo_event", demoEvent);
const LoginEvent = ddl.eventTrigger("login_event", "demo_login_event", loginEvent);
const EventPayload = sql.Enum(.{ .extension = config.name, .name = "event_payload" }, enum { installed });
const builtin = @import("builtin");
const ModeScalar = if (builtin.mode == .debug and builtin.link_libc and !builtin.strip_debug_info) i32 else i64;
const ArchScalar = if (builtin.position_independent_code and (builtin.cpu.arch == .aarch64 or
    (builtin.cpu.arch == .x86_64 and std.mem.eql(u8, builtin.cpu.model.name, "x86_64")))) i16 else i64;
fn modeEcho(value: ModeScalar) ModeScalar {
    backend();
    return value;
}
fn archEcho(value: ArchScalar) ArchScalar {
    backend();
    return value;
}
const ArtifactScalar = if (builtin.output_mode == .Lib) i32 else i64;
fn artifactEcho(value: ArtifactScalar) ArtifactScalar {
    backend();
    return value;
}
// Generated tags vary by server version, so exercise them in the metadata probe.
const NodeTag = blk: {
    @setEvalBranchQuota(1000000);
    break :blk sql.Enum(.{ .extension = config.name, .name = "node_tag" }, z.node.Tag);
};
const Text = sql.Enum(.{ .extension = config.name, .name = "text" }, enum { ok });
const Point = sql.Enum(.{ .extension = config.name, .name = "point" }, enum { ok });
const BasePoint = sql.Custom(.{ .extension = config.name, .name = "point" }, Codec);
pub const items = if (std.mem.eql(u8, config.name, "artifact_metadata")) .{
    ddl.function("artifact_echo", "demo_artifact", artifactEcho, .{}),
} else if (std.mem.eql(u8, config.name, "target_metadata")) .{
    ddl.define(NodeTag),
    ddl.function("mode_echo", "demo_mode", modeEcho, .{}),
    ddl.function("arch_echo", "demo_arch", archEcho, .{}),
} else if (std.mem.eql(u8, config.name, "demo_events_extension")) .{
    ddl.define(EventPayload),
} else if (std.mem.eql(u8, config.name, "demo_login")) .{
    LoginEvent,
    ddl.function("login_seen", "demo_login_seen", loginSeen, .{ .volatility = .@"volatile" }),
    // Deliberately fail if this metadata variant is requested with an older SDK.
    ddl.bindEventTrigger("pgzx_demo_login", LoginEvent, .{ .event = .login }),
} else if (std.mem.eql(u8, config.name, "fix5_text")) .{ddl.define(Text)} else if (std.mem.eql(u8, config.name, "fix5_point")) .{ddl.define(Point)} else if (std.mem.eql(u8, config.name, "fix5_base")) .{ddl.base(BasePoint, "demo_token_in", "demo_token_out")} else .{
    ddl.function("echo", "demo_echo", echo, .{}),
    ddl.function("echo", "demo_integer", integer, .{ .strict = true }),
    ddl.function("echo_array", "demo_array", array, .{}),
    ddl.function("echo_nested", "demo_nested", nested, .{}),
    ddl.define(Nested),
    ddl.define(Row),
    ddl.define(Mood),
    // pg_catalog.int4in(cstring) has the same input signature but returns integer.
    ddl.base(Token, "int4in", "int4out"),
    ddl.setFunction("series", "demo_series", series, .{}),
    ddl.streamFunction("stream_series", "demo_stream_series", streamSeries, .{ .strict = true }),
    ddl.streamFunction("stream_table", "demo_stream_table", streamTable, .{}),
    ddl.streamFunction("stream_named", "demo_stream_named", streamNamed, .{}),
    ddl.aggregate("ddl_initialized", "demo_strict_step", mismatch, "demo_strict_final", final, .{ .initial = "10", .step = .{ .strict = true } }),
    ddl.aggregate("ddl_zero", "demo_zero_step", empty, "demo_zero_final", final, .{ .initial = "10", .step = .{ .strict = true } }),
    ddl.aggregate("ddl_matched", "demo_match_step", match, "demo_match_final", final, .{ .step = .{ .strict = true } }),
    // The pg_catalog functions with these signatures subtract and negate.
    ddl.aggregate("ddl_collision", "int8mi", match, "int8um", final, .{ .step = .{ .strict = true } }),
    ddl.parallelAggregate("my_sum", sum_parts, .{ .parallel = .safe }),
    ddl.parallelAggregate("reference_sum", reference_parts, .{ .parallel = .safe }),
    ddl.parallelAggregate("managed_sum", managed_parts, .{ .parallel = .safe }),
    ddl.function("transport_receipt", "demo_transport_receipt", transportReceipt, .{ .volatility = .@"volatile" }),
    ddl.movingAggregate("window_sum", window_parts, .{ .parallel = .safe }),
    ddl.movingAggregate("counted_window_sum", counted_window_parts, .{}),
    ddl.function("inverse_calls", "demo_inverse_calls", inverseCalls, .{ .volatility = .@"volatile" }),
    DemoEvent,
    ddl.eventTrigger("demo_event_unbound", "demo_event_unbound", unboundEvent),
    LoginEvent,
    ddl.function("login_seen", "demo_login_seen", loginSeen, .{ .volatility = .@"volatile" }),
    ddl.function("event_arm", "demo_event_arm", eventArm, .{ .volatility = .@"volatile" }),
    ddl.function("event_count", "demo_event_count", eventCount, .{ .volatility = .@"volatile" }),
    ddl.bindEventTrigger("pgzx_demo_start", DemoEvent, .{ .event = .ddl_command_start, .tags = &.{ "CREATE TABLE", "ALTER TABLE" } }),
    ddl.bindEventTrigger("pgzx_demo_end", DemoEvent, .{ .event = .ddl_command_end, .tags = &.{ "CREATE TABLE", "ALTER TABLE", "CREATE TYPE" } }),
    ddl.bindEventTrigger("pgzx_demo_drop", DemoEvent, .{ .event = .sql_drop, .tags = &.{"DROP TABLE"} }),
    ddl.bindEventTrigger("pgzx_demo_rewrite", DemoEvent, .{ .event = .table_rewrite, .tags = &.{"ALTER TABLE"} }),
};
