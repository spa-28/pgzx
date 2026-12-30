// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");
const pgzx = @import("pgzx");
const pg = pgzx.c;

comptime {
    pgzx.fmgr.PG_MODULE_MAGIC();
}

var prev_ExecutorStart_hook: pg.ExecutorStart_hook_type = null;
var prev_ExecutorFinish_hook: pg.ExecutorFinish_hook_type = null;
var prev_ExecutorCheckPerms_hook: pg.ExecutorCheckPerms_hook_type = null;

pub const std_options = std.Options{
    .log_level = .debug,
    .logFn = pgzx.elog.logFn,
};

const Commands = enum {
    CMD_UNKNOWN,
    CMD_SELECT,
    CMD_UPDATE,
    CMD_INSERT,
    CMD_DELETE,
    CMD_MERGE,
    CMD_UTILITY,
    CMD_NOTHING,
};

const AuditEvent = struct {
    command: Commands,
    commandText: []const u8,
    relations: ?std.ArrayList(RelEntry) = null,

    queryContext: ?pg.MemoryContext = null,

    memctx: pgzx.mem.MemoryContextAllocator,
};

const RelEntry = struct {
    rel_oid: pg.Oid,
    rel_name: []u8,
    rel_namespace_oid: pg.Oid,
    rel_namespace_name: []u8,
};

const EventsError = error{
    EventNotFound,
};

var audit_events_list: ?std.ArrayList(*AuditEvent) = null;
var global_memctx: pgzx.mem.MemoryContextAllocator = undefined;

const settings = struct {
    var log_statement: pgzx.guc.CustomBoolVariable = undefined;

    fn register() void {
        log_statement.register(.{
            .name = "pgaudit_zig.log_statement",
            .short_desc =
            \\ Specifies whether logging will include the statement text and
            \\ parameters. Depending on requirements, the full statement text might
            \\ not be required in the audit log. The default is true.
            ,
            .initial_value = true,
            .flags = pg.PGC_SUSET,
        });
    }
};

pub export fn _PG_init() void {
    // Setup logging. We want to see all messages in the client session ;)
    pgzx.elog.options.postgresLogFnLeven = pg.LOG;

    prev_ExecutorStart_hook = pg.ExecutorStart_hook;
    pg.ExecutorStart_hook = pgaudit_zig_ExecutorStart_hook;

    prev_ExecutorFinish_hook = pg.ExecutorFinish_hook;
    pg.ExecutorFinish_hook = pgaudit_zig_ExecutorFinish_hook;

    prev_ExecutorCheckPerms_hook = pg.ExecutorCheckPerms_hook;
    pg.ExecutorCheckPerms_hook = if (pg.PG_VERSION_NUM >= 160000)
        pgaudit_zig_ExecutorCheckPerms_hook
    else
        pgaudit_zig_ExecutorCheckPerms_hook_pg15;

    std.log.debug("pgaudit_zig: hooks installed\n", .{});
}

// Return the session local list of audit events. Initialized the memory context and the list if necessary.
fn getAuditList() error{PGErrorStack}!*std.ArrayList(*AuditEvent) {
    if (audit_events_list) |*list| {
        return list;
    }

    settings.register();

    // Create a memory context for the global list. The parent is TopMemoryContext, so it will never be destroyed.
    global_memctx = pgzx.mem.createAllocSetContext("pgaudit_zig_context_global", .{ .parent = pg.TopMemoryContext }) catch |err| {
        return pgzx.elog.Error(@src(), "pgaudit_zig: failed to create memory context: {}\n", .{err});
    };
    audit_events_list = std.ArrayList(*AuditEvent).empty;
    return &audit_events_list.?;
}

fn executorStartHook(queryDesc: [*c]pg.QueryDesc, eflags: c_int) !void {
    var memctx = try pgzx.mem.createAllocSetContext("pgaudit_zig_context", .{ .parent = pg.CurrentMemoryContext });
    const allocator = memctx.allocator();

    const commandText = try allocator.dupe(u8, std.mem.span(queryDesc.*.sourceText));

    const event = try allocator.create(AuditEvent);
    event.* = .{
        .command = @fromBackingInt(@intCast(queryDesc.*.operation)),
        .commandText = commandText,
        .memctx = memctx,
    };

    var audit_list = try getAuditList();
    // Start and finish can both raise PostgreSQL errors before the event is popped.
    try memctx.registerAllocResetCallback(event, pgaudit_zig_MemoryContextCallback);
    try audit_list.append(global_memctx.allocator(), event);

    if (prev_ExecutorStart_hook) |hook| {
        hook(queryDesc, eflags);
    } else {
        // we still need to call the standard hook
        pg.standard_ExecutorStart(queryDesc, eflags);
    }

    // reading queryDesc.*.estate.*.es_query_cxt needs to happen *after* calling the standard hook.
    // However, we need the event in the list before calling the standard hook, because it calls the CheckPerms hook.
    event.queryContext = queryDesc.*.estate.*.es_query_cxt;
    pg.MemoryContextSetParent(memctx.context(), event.queryContext.?);
}

fn pgaudit_zig_ExecutorStart_hook(queryDesc: [*c]pg.QueryDesc, eflags: c_int) callconv(.c) void {
    std.log.debug("pgaudit_zig: ExecutorStart_hook\n", .{});

    executorStartHook(queryDesc, eflags) catch |err| pgzx.elog.throwAsPostgresError(@src(), err);
}

fn executorCheckPermsHook(rangeTables: [*c]pg.List, rtePermInfos: [*c]pg.List, violation: bool) error{ OutOfMemory, PGErrorStack }!bool {
    if (prev_ExecutorCheckPerms_hook) |hook| {
        const allowed = if (pg.PG_VERSION_NUM >= 160000)
            hook(rangeTables, rtePermInfos, violation)
        else
            hook(rangeTables, violation);
        if (!allowed) return false;
    }

    // COPY also checks permissions outside ExecutorStart, even with an open cursor.
    const list = audit_events_list orelse return true;
    const event = list.getLastOrNull() orelse return true;
    if (event.queryContext != null) return true;
    var allocator = event.memctx.allocator();

    var relList = std.ArrayList(RelEntry).empty;
    errdefer relList.deinit(allocator);

    var errctx = pgzx.err.Context.init();
    defer errctx.deinit();
    if (errctx.pg_try()) {
        var it = pgzx.PointerListOf(pg.RangeTblEntry).initFrom(rangeTables).iterator();
        while (it.next()) |rte| {
            const relOid = rte.?.relid;
            const relNamespaceOid = pg.get_rel_namespace(relOid);

            if (pg.IsCatalogNamespace(relNamespaceOid) or relOid == 0 or relNamespaceOid == 0) {
                continue;
            }

            const namespaceName = pg.get_namespace_name(relNamespaceOid);
            const relName = pg.get_rel_name(relOid);

            const relEntry = RelEntry{
                .rel_oid = relOid,
                .rel_name = try allocator.dupe(u8, std.mem.span(relName)),
                .rel_namespace_oid = relNamespaceOid,
                .rel_namespace_name = try allocator.dupe(u8, std.mem.span(namespaceName)),
            };
            try relList.append(allocator, relEntry);

            std.log.debug("pgaudit_zig: ExecutorCheckPerms_hook: relNamespaceOid: {}, relOid: {}\n", .{ relNamespaceOid, relOid });
            std.log.debug("pgaudit_zig: ExecutorCheckPerms_hook: namespace: {s}, rel: {s}\n", .{ namespaceName, relName });
        }
        event.relations = relList;
    } else {
        return errctx.errorValue();
    }

    return true;
}

// ExecutorCheckPerms_hook gained the rtePermInfos argument in PG16.
pub fn pgaudit_zig_ExecutorCheckPerms_hook(rangeTables: [*c]pg.List, rtePermInfos: [*c]pg.List, violation: bool) callconv(.c) bool {
    std.log.debug("pgaudit_zig: ExecutorCheckPerms_hook\n", .{});
    return executorCheckPermsHook(rangeTables, rtePermInfos, violation) catch |err| pgzx.elog.throwAsPostgresError(@src(), err);
}

pub fn pgaudit_zig_ExecutorCheckPerms_hook_pg15(rangeTables: [*c]pg.List, violation: bool) callconv(.c) bool {
    return pgaudit_zig_ExecutorCheckPerms_hook(rangeTables, null, violation);
}

fn pgaudit_zig_ExecutorFinish_hook(queryDesc: [*c]pg.QueryDesc) callconv(.c) void {
    std.log.debug("pgaudit_zig: ExecutorFinish_hook\n", .{});

    // Finish can run nested queries via AFTER triggers. Look up our event afterwards.
    if (prev_ExecutorFinish_hook) |hook| {
        hook(queryDesc);
    } else {
        pg.standard_ExecutorFinish(queryDesc);
    }

    const audit_list = if (audit_events_list) |*list| list else return;
    const event = popEvent(audit_list, queryDesc.*.estate.*.es_query_cxt) catch |err| {
        pgzx.elog.Log(@src(), "pgaudit_zig: failed to pop event from audit_events_list: {}\n", .{err});
        return;
    };
    defer freeEvent(event);

    logAuditEvent(event) catch |err| {
        std.log.err("pgaudit_zig: failed to log audit event: {}\n", .{err});
    };
}

fn popEvent(event_list: *std.ArrayList(*AuditEvent), memctx: pg.MemoryContext) error{EventNotFound}!*AuditEvent {
    const idx = try findEvent(event_list, memctx);
    return event_list.swapRemove(idx);
}

fn findEvent(event_list: *std.ArrayList(*AuditEvent), memctx: pg.MemoryContext) error{EventNotFound}!usize {
    for (event_list.items, 0..) |event, i| {
        if (event.queryContext) |cxt| {
            if (cxt == memctx) {
                return i;
            }
        }
    }
    return error.EventNotFound;
}

fn freeEvent(event: *AuditEvent) void {
    std.log.debug("pgaudit_zig: freeEvent\n", .{});

    // destroying the memory context frees everything we have allocated in it.
    var memctx = event.memctx;
    memctx.deinit();
}

fn pgaudit_zig_MemoryContextCallback(event: *AuditEvent) void {
    // The event's own context is already being destroyed. Only unlink the event.
    const list = &audit_events_list.?;
    if (std.mem.findScalar(*AuditEvent, list.items, event)) |idx| {
        _ = list.swapRemove(idx);
    }
}

fn eventToJSON(event: *AuditEvent) !std.Io.Writer.Allocating {
    // Keep the JSON buffer in the event's context, not the caller's current context.
    var json: std.Io.Writer.Allocating = .init(event.memctx.allocator());
    errdefer json.deinit();
    const writer = &json.writer;
    _ = try writer.write("{\"operation\": ");
    try std.json.Stringify.encodeJsonString(@tagName(event.command), .{}, writer);

    if (event.relations) |relations| {
        _ = try writer.write(", \"relations\": [");

        for (relations.items, 0..) |rel, i| {
            if (i != 0) {
                _ = try writer.write(", ");
            }
            _ = try writer.write("{");
            _ = try writer.write("\"relOid\": ");
            try writer.print("{d}", .{rel.rel_oid});
            _ = try writer.write(", \"relname\": ");
            try std.json.Stringify.encodeJsonString(rel.rel_name, .{}, writer);
            _ = try writer.write(", \"namespaceOid\": ");
            try writer.print("{d}", .{rel.rel_namespace_oid});
            _ = try writer.write(", \"relnamespaceName\": ");
            try std.json.Stringify.encodeJsonString(rel.rel_namespace_name, .{}, writer);
            _ = try writer.write("}");
        }
        _ = try writer.write("]");
    }

    if (settings.log_statement.value) {
        _ = try writer.write(", \"commandText\": ");
        try std.json.Stringify.encodeJsonString(event.commandText, .{}, writer);
    }
    _ = try writer.write("}");
    return json;
}

fn logAuditEvent(event: *AuditEvent) !void {
    std.log.debug("pgaudit_zig: logAuditEvent\n", .{});

    var json = try eventToJSON(event);
    defer json.deinit();
    std.log.debug("pgaudit_zig: logAuditEvent: {s}\n", .{json.written()});
}

const Tests = struct {

    // Test that exercises adding, searching, and removing an event from the global list.
    pub fn testAddAndRemoveEvent() !void {
        var memctx = try pgzx.mem.createAllocSetContext("pgaudit_zig_tests_context", .{ .parent = pg.CurrentMemoryContext });
        defer memctx.deinit();
        const allocator = memctx.allocator();

        const query_ctx = memctx.context();

        const event = try allocator.create(AuditEvent);
        event.* = .{
            .command = Commands.CMD_SELECT,
            .commandText = "select test()",
            .memctx = memctx,
            .queryContext = query_ctx,
        };

        const list = try getAuditList();
        try list.append(global_memctx.allocator(), event);

        const last = list.getLast();
        try std.testing.expectEqual(event, last);

        const popped = try popEvent(list, query_ctx);
        try std.testing.expectEqual(event, popped);

        try std.testing.expectEqual(0, list.items.len);
    }

    pub fn testFinishWithoutAuditEvent() !void {
        const saved = prev_ExecutorFinish_hook;
        defer prev_ExecutorFinish_hook = saved;
        prev_ExecutorFinish_hook = struct {
            fn finish(desc: [*c]pg.QueryDesc) callconv(.c) void {
                desc.*.estate.*.es_processed += 1;
            }
        }.finish;

        var estate = std.mem.zeroes(pg.EState);
        estate.es_query_cxt = pg.CurrentMemoryContext;
        var desc = std.mem.zeroes(pg.QueryDesc);
        desc.estate = &estate;
        pg.ExecutorFinish(&desc);
        try std.testing.expectEqual(1, estate.es_processed);
    }

    pub fn testCheckPermsWithoutAuditEvent() !void {
        const Previous = struct {
            var tables = std.mem.zeroes(pg.List);
            var infos = std.mem.zeroes(pg.List);
            var calls: usize = 0;

            fn check(ranges: [*c]pg.List, perms: [*c]pg.List, violation: bool) callconv(.c) bool {
                calls += 1;
                return ranges == &tables and perms == &infos and !violation;
            }

            fn check15(ranges: [*c]pg.List, violation: bool) callconv(.c) bool {
                return check(ranges, &infos, violation);
            }
        };
        const saved = prev_ExecutorCheckPerms_hook;
        defer prev_ExecutorCheckPerms_hook = saved;
        Previous.calls = 0;
        prev_ExecutorCheckPerms_hook = if (pg.PG_VERSION_NUM >= 160000) Previous.check else Previous.check15;

        for ([_]bool{ true, false }) |violation| {
            const allowed = if (pg.PG_VERSION_NUM >= 160000)
                pg.ExecutorCheckPerms_hook.?(&Previous.tables, &Previous.infos, violation)
            else
                pg.ExecutorCheckPerms_hook.?(&Previous.tables, violation);
            try std.testing.expectEqual(!violation, allowed);
        }
        try std.testing.expectEqual(2, Previous.calls);
    }

    pub fn testAfterInsertTrigger() !void {
        const disposable = pg.getenv("PGZX_TEST_DISPOSABLE");
        if (disposable == null or !std.mem.eql(u8, std.mem.span(disposable), "1")) return error.SkipZigTest;

        const session = try pgzx.spi.connect();
        defer pgzx.spi.finish();
        const events = try getAuditList();
        const before = events.items.len;
        // The first trigger fails in a subtransaction. The next must run exactly once.
        _ = try pgzx.spi.exec(
            \\CREATE TEMP TABLE audit_test (n int CHECK (n <> 0)) ON COMMIT DROP;
            \\CREATE FUNCTION pg_temp.mark_insert() RETURNS trigger LANGUAGE plpgsql AS $$
            \\BEGIN INSERT INTO audit_test VALUES (NEW.n + 1); RETURN NULL; END $$;
            \\CREATE TRIGGER mark AFTER INSERT ON audit_test FOR EACH ROW
            \\  WHEN (NEW.n < 2) EXECUTE FUNCTION pg_temp.mark_insert();
            \\DO $$ BEGIN INSERT INTO audit_test VALUES (-1);
            \\EXCEPTION WHEN check_violation THEN NULL; END $$;
            \\INSERT INTO audit_test VALUES (1);
        , .{});
        var rows = try session.query("SELECT n FROM audit_test WHERE n = 2", .{});
        defer rows.deinit();
        try std.testing.expect(rows.next());
        try std.testing.expect(!rows.next());
        try std.testing.expectEqual(before, events.items.len);
    }

    pub fn testEventToJSON() !void {
        var memctx = try pgzx.mem.createAllocSetContext("pgaudit_zig_tests_context", .{ .parent = pg.CurrentMemoryContext });
        defer memctx.deinit();
        var scratch = try pgzx.mem.createTempAllocSet("pgaudit_zig_tests_scratch", .{ .parent = memctx.context() });
        defer scratch.deinit();

        const statement = "select 'a long audit message that grows the JSON buffer " ++
            "without depending on which PostgreSQL memory context is active'";
        var event = AuditEvent{
            .command = Commands.CMD_SELECT,
            .commandText = statement,
            .memctx = memctx,
        };
        var json = try eventToJSON(&event);
        defer json.deinit();

        const expected = "{\"operation\": \"CMD_SELECT\", \"commandText\": \"" ++ statement ++ "\"}";
        try std.testing.expectEqualSlices(u8, expected, json.written());
        try std.testing.expectEqual(memctx.context(), pg.GetMemoryChunkContext(@constCast(json.written().ptr)));
    }
};

comptime {
    pgzx.testing.registerTests(@import("build_options").testfn, .{Tests});
}
