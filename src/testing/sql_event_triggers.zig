const std = @import("std");
const z = @import("../pgzx.zig");
const sql = z.sql;

fn seeStart(e: *const sql.EventTrigger) !void {
    if (e.event != .ddl_command_start or e.parse_tree == null or e.command_tag != z.pg.CMDTAG_CREATE_TABLE)
        return error.WrongStart;
    receipt.start += 1;
}

pub fn testEventWrongContext() !void {
    const boundary = @import("../pgzx/sql/event_trigger.zig");
    const s = try z.spi.connect();
    defer z.spi.finish();
    _ = try z.spi.exec("CREATE FUNCTION pg_temp.pgzx_event_start() RETURNS event_trigger AS '$libdir/pgzx_unit','pgzx_event_start' LANGUAGE C", .{});
    var rows = try s.queryTyped(sql.Oid, "SELECT 'pg_temp.pgzx_event_start()'::regprocedure::oid", .{});
    defer rows.deinit();
    var info: z.pg.FmgrInfo = std.mem.zeroes(z.pg.FmgrInfo);
    info.fn_oid = (try rows.next()).?.value;
    var call: z.pg.FunctionCallInfoBaseData = std.mem.zeroes(z.pg.FunctionCallInfoBaseData);
    call.flinfo = &info;
    var node = z.pg.Node{ .type = z.pg.T_TriggerData };
    call.context = &node;
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(seeStart, &call));
}

fn noop(_: *const sql.EventTrigger) void {}

pub fn testEventNativeMetadataAndPhases() !void {
    const pg = z.pg;
    const boundary = @import("../pgzx/sql/event_trigger.zig");
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, null));
    var call: pg.FunctionCallInfoBaseData = std.mem.zeroes(pg.FunctionCallInfoBaseData);
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
    var info: pg.FmgrInfo = std.mem.zeroes(pg.FmgrInfo);
    call.flinfo = &info;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
    const s = try z.spi.connect();
    defer z.spi.finish();
    _ = try z.spi.exec(
        \\CREATE FUNCTION pg_temp.pgzx_event_noop() RETURNS event_trigger AS '$libdir/pgzx_unit','pgzx_event_noop' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_event_arg(integer) RETURNS event_trigger AS '$libdir/pgzx_unit','pgzx_event_noop' LANGUAGE C;
        \\CREATE FUNCTION pg_temp.pgzx_event_scalar() RETURNS void AS '$libdir/pgzx_unit','pgzx_event_noop' LANGUAGE C;
    , .{});
    var oids = try s.queryTyped(sql.Oid, "SELECT oid FROM pg_proc WHERE oid IN ('pg_temp.pgzx_event_noop()'::regprocedure,'pg_temp.pgzx_event_arg(integer)'::regprocedure,'pg_temp.pgzx_event_scalar()'::regprocedure) ORDER BY oid", .{});
    defer oids.deinit();
    info.fn_oid = (try oids.next()).?.value;
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    var data: pg.EventTriggerData = std.mem.zeroes(pg.EventTriggerData);
    data.type = pg.T_EventTriggerData;
    call.context = @ptrCast(&data);
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    data.event = "not_an_event";
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    data.event = "ddl_command_start";
    data.tag = std.math.maxInt(pg.CommandTag);
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    data.tag = 0;
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    data.tag = pg.CMDTAG_CREATE_TABLE;
    var tree = pg.Node{ .type = pg.T_CreateStmt };
    data.parsetree = &tree;
    try boundary.invoke(seeStart, &call);
    info.fn_retset = true;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
    info.fn_retset = false;
    info.fn_nargs = 1;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
    info.fn_nargs = 0;
    call.nargs = 1;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
    call.nargs = 0;
    inline for (.{ "ddl_command_start", "ddl_command_end", "sql_drop", "table_rewrite" }) |event| {
        data.event = event;
        try boundary.invoke(noop, &call);
    }
    try z.err.wrap(pg.fmgr_info, .{ info.fn_oid, &info });
    call.isnull = false;
    try std.testing.expectEqual(@as(pg.Datum, 0), info.fn_addr.?(&call));
    try std.testing.expect(call.isnull);
    data.event = "login";
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    data.parsetree = null;
    try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    if (comptime pg.PG_VERSION_NUM >= 170000) {
        data.tag = pg.CMDTAG_LOGIN;
        try boundary.invoke(noop, &call);
        data.parsetree = &tree;
        try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
        data.event = "ddl_command_end";
        try std.testing.expectError(error.SqlEventTriggerContext, boundary.invoke(noop, &call));
    }
    // These are rejected before attempting to interpret the native context.
    info.fn_oid = (try oids.next()).?.value;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
    info.fn_oid = (try oids.next()).?.value;
    try std.testing.expectError(error.SqlTypeMismatch, boundary.invoke(noop, &call));
}

pub fn testEventPhaseChecksBeforeSPI() !void {
    const s = try z.spi.connect();
    z.spi.finish(); // A query would fail with SPIClosed instead.
    inline for (std.meta.tags(sql.EventTrigger.Event)) |event| {
        const e = sql.EventTrigger{ .event = event, .tag = "CREATE TABLE", .command_tag = z.pg.CMDTAG_CREATE_TABLE, .parse_tree = null, ._generation = z.err.errorGeneration() };
        if (event != .ddl_command_end) try std.testing.expectError(error.SqlEventTriggerPhase, e.commands(s));
        if (event != .sql_drop) try std.testing.expectError(error.SqlEventTriggerPhase, e.droppedObjects(s));
        if (event != .table_rewrite) try std.testing.expectError(error.SqlEventTriggerPhase, e.rewrite(s));
    }
    const r = sql.EventTrigger.Rewrite{ .table_oid = .{ .value = 1 }, .reasons = z.pg.AT_REWRITE_COLUMN_REWRITE | z.pg.AT_REWRITE_DEFAULT_VAL };
    try std.testing.expect(r.has(.column_rewrite) and r.has(.default_val));
    try std.testing.expect(!r.has(.alter_persistence) and !r.has(.access_method));
}

pub fn testEventNullableAddressArrays() !void {
    const s = try z.spi.connect();
    defer z.spi.finish();
    var rows = try s.queryTyped(sql.EventTrigger.DroppedObject, "SELECT 1259::oid,1::oid,0::int4,true,false,false,'table'::text,NULL::text,NULL::text,NULL::text,NULL::text[],ARRAY[]::text[]", .{});
    defer rows.deinit();
    const row = (try rows.next()).?;
    try std.testing.expect(row.address_names == null);
    try std.testing.expect(row.address_args != null);
    try std.testing.expectEqual(@as(usize, 0), row.address_args.?.elements.len);
    try std.testing.expect(try rows.next() == null);
}

fn metadataOnly(_: *const sql.EventTrigger) error{Never}!void {
    @compileError("event metadata analyzed callback body");
}
fn metadataInferred(_: *const sql.EventTrigger) !void {
    @compileError("event metadata analyzed inferred callback body");
}

// Test-only receipts: no event, native tree, SPI handle or row is retained.
const Receipt = struct {
    start: i32 = 0,
    commands: i32 = 0,
    nullable: i32 = 0,
    multi: i32 = 0,
    nested: i32 = 0,
    original: i32 = 0,
    dependent: i32 = 0,
    temporary: i32 = 0,
    addresses: i32 = 0,
    rewrite: i32 = 0,
};
var receipt: Receipt = .{};
var nesting = false;
var cleaned = false;
var continued = false;
var failure_mode: i32 = 0;

fn reset() void {
    receipt = .{};
}
fn count(which: i32) i32 {
    return switch (which) {
        0 => receipt.start,
        1 => receipt.commands,
        2 => receipt.nullable,
        3 => receipt.multi,
        4 => receipt.nested,
        5 => receipt.original,
        6 => receipt.dependent,
        7 => receipt.temporary,
        8 => receipt.addresses,
        9 => receipt.rewrite,
        else => -1,
    };
}

fn observe(e: *const sql.EventTrigger) !void {
    try std.testing.expect(e.parse_tree != null);
    const tree = e.parse_tree;
    const s = try z.spi.connect();
    defer z.spi.finish();
    if (e.event != .ddl_command_end) try std.testing.expectError(error.SqlEventTriggerPhase, e.commands(s));
    if (e.event != .sql_drop) try std.testing.expectError(error.SqlEventTriggerPhase, e.droppedObjects(s));
    if (e.event != .table_rewrite) try std.testing.expectError(error.SqlEventTriggerPhase, e.rewrite(s));
    switch (e.event) {
        .ddl_command_end => {
            var rows = try e.commands(s);
            defer rows.deinit();
            while (try rows.next()) |c| {
                try std.testing.expect(!c.in_extension);
                receipt.commands += 1;
                if (std.mem.eql(u8, c.command_tag, "GRANT")) {
                    try std.testing.expect(c.classid == null and c.objid == null and c.objsubid == null);
                    try std.testing.expect(c.schema_name == null and c.object_identity == null);
                    receipt.nullable += 1;
                }
                if (c.schema_name) |schema| {
                    if (std.mem.eql(u8, schema, "pgzx_event_multi")) {
                        try std.testing.expectEqualStrings("CREATE TABLE", c.command_tag);
                        try std.testing.expectEqualStrings("table", c.object_type);
                        try std.testing.expect(std.mem.eql(u8, c.object_identity.?, "pgzx_event_multi.one") or
                            std.mem.eql(u8, c.object_identity.?, "pgzx_event_multi.two"));
                        try std.testing.expect(e.command_tag == z.pg.CMDTAG_CREATE_SCHEMA);
                        try std.testing.expectEqualStrings("CREATE SCHEMA", e.tag);
                        try std.testing.expect(c.classid.?.value == z.pg.RelationRelationId and c.objid.?.value != 0 and c.objsubid.? == 0);
                        receipt.multi += 1;
                    }
                }
                if (c.object_identity) |identity| {
                    if (std.mem.eql(u8, identity, "public.pgzx_event_outer")) {
                        try std.testing.expectEqualStrings("CREATE TABLE", c.command_tag);
                        try std.testing.expectEqualStrings("public", c.schema_name.?);
                        try std.testing.expect(!nesting);
                        nesting = true;
                        defer nesting = false;
                        {
                            const child = try z.spi.connect();
                            defer z.spi.finish();
                            // Both nested DDL and nested SPI must leave this iterator,
                            // its owned row and the outer invocation intact.
                            var nested = try child.queryTyped(i32, "CREATE TABLE pgzx_event_inner(v integer); SELECT 42::int4", .{});
                            defer nested.deinit();
                            try std.testing.expectEqual(42, (try nested.next()).?);
                        }
                        try std.testing.expectEqualStrings("public.pgzx_event_outer", identity);
                        try std.testing.expectEqualStrings("CREATE TABLE", e.tag);
                    } else if (std.mem.eql(u8, identity, "public.pgzx_event_inner")) {
                        try std.testing.expect(nesting);
                        receipt.nested += 1;
                    }
                }
            }
        },
        .sql_drop => {
            try std.testing.expectEqualStrings("DROP TABLE", e.tag);
            try std.testing.expect(e.command_tag == z.pg.CMDTAG_DROP_TABLE);
            var rows = try e.droppedObjects(s);
            defer rows.deinit();
            while (try rows.next()) |o| {
                try std.testing.expect(o.classid.value != 0 and o.objid.value != 0);
                if (o.classid.value != z.pg.RelationRelationId or o.objsubid != 0) continue;
                const name = o.object_name orelse continue;
                if (std.mem.startsWith(u8, name, "pgzx_event_drop_")) {
                    try std.testing.expect(o.original and !o.is_temporary);
                    try std.testing.expectEqualStrings("table", o.object_type);
                    try std.testing.expectEqualStrings("public", o.schema_name.?);
                    try std.testing.expect(std.mem.startsWith(u8, o.object_identity.?, "public.pgzx_event_drop_"));
                    const names = o.address_names.?;
                    try std.testing.expectEqual(@as(usize, 2), names.elements.len);
                    try std.testing.expectEqualStrings("public", names.elements[0].?);
                    try std.testing.expectEqualStrings(name, names.elements[1].?);
                    try std.testing.expectEqual(@as(usize, 0), o.address_args.?.elements.len);
                    receipt.original += 1;
                    receipt.addresses += 1;
                } else if (std.mem.eql(u8, name, "pgzx_event_view")) {
                    try std.testing.expect(!o.original and o.normal and !o.is_temporary);
                    try std.testing.expectEqualStrings("view", o.object_type);
                    receipt.dependent += 1;
                } else if (std.mem.eql(u8, name, "pgzx_event_temp")) {
                    try std.testing.expect(o.original and o.is_temporary);
                    try std.testing.expectEqualStrings("table", o.object_type);
                    try std.testing.expectEqualStrings("pg_temp", o.schema_name.?);
                    try std.testing.expectEqual(@as(usize, 2), o.address_names.?.elements.len);
                    try std.testing.expectEqualStrings("pg_temp", o.address_names.?.elements[0].?);
                    try std.testing.expectEqualStrings(name, o.address_names.?.elements[1].?);
                    try std.testing.expectEqual(@as(usize, 0), o.address_args.?.elements.len);
                    receipt.temporary += 1;
                }
            }
        },
        .table_rewrite => {
            try std.testing.expectEqualStrings("ALTER TABLE", e.tag);
            try std.testing.expect(e.command_tag == z.pg.CMDTAG_ALTER_TABLE);
            const rewrite = try e.rewrite(s);
            var oid = try s.queryTyped(sql.Oid, "SELECT 'pgzx_event_rewrite'::regclass::oid", .{});
            defer oid.deinit();
            try std.testing.expectEqual((try oid.next()).?.value, rewrite.table_oid.value);
            try std.testing.expect(rewrite.has(.column_rewrite));
            try std.testing.expectEqual(@as(u32, z.pg.AT_REWRITE_COLUMN_REWRITE), rewrite.reasons);
            receipt.rewrite += 1;
        },
        else => return error.UnexpectedEvent,
    }
    try std.testing.expect(e.parse_tree == tree);
}

fn setFailure(mode: i32) void {
    failure_mode = mode;
    cleaned = false;
    continued = false;
}
fn wasCleaned() bool {
    return cleaned;
}
fn didContinue() bool {
    return continued;
}
fn fail(e: *const sql.EventTrigger) !void {
    defer cleaned = true;
    const s = try z.spi.connect();
    defer z.spi.finish();
    switch (failure_mode) {
        0 => return error.EventCallbackFailed,
        1 => _ = try s.queryTyped(i32, "SELECT 1 / 0", .{}),
        2, 3, 4 => {
            _ = s.queryTyped(i32, "SELECT 1 / 0", .{}) catch null;
            if (failure_mode == 3) return error.EventCallbackFailed;
            if (failure_mode == 4) {
                // The original SQLSTATE wins, and no fresh SPI query is issued.
                _ = try e.commands(s);
                continued = true;
            }
        },
        else => return error.UnknownFailureMode,
    }
}

fn failPhase(e: *const sql.EventTrigger) !void {
    defer cleaned = true;
    const s = try z.spi.connect();
    z.spi.finish(); // Phase rejection must precede any use of this closed session.
    switch (failure_mode) {
        0 => _ = try e.commands(s),
        1 => _ = try e.droppedObjects(s),
        2 => _ = try e.rewrite(s),
        else => return error.UnknownFailureMode,
    }
}

comptime {
    @import("../pgzx/sql/event_trigger.zig").validate(metadataOnly);
    @import("../pgzx/sql/event_trigger.zig").validate(metadataInferred);
    sql.eventTrigger("pgzx_event_phase", failPhase);
    sql.function("pgzx_event_disposable", @import("fmgr.zig").requireDisposable);
    sql.function("pgzx_event_reset", reset);
    sql.function("pgzx_event_count", count);
    sql.function("pgzx_event_failure", setFailure);
    sql.function("pgzx_event_cleaned", wasCleaned);
    sql.function("pgzx_event_continued", didContinue);
    sql.eventTrigger("pgzx_event_observe", observe);
    sql.eventTrigger("pgzx_event_fail", fail);
    sql.eventTrigger("pgzx_event_start", seeStart);
    sql.eventTrigger("pgzx_event_noop", noop);
}
