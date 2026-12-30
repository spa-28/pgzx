const std = @import("std");
const pg = @import("pgzx_pgsys");
const named = @import("named.zig");
const codec = @import("codec.zig");
const callChecked = @import("function.zig").callChecked;
const mem = @import("../mem.zig");
const varlena = @import("varlena.zig");
const Origin = @import("bytea.zig").Bytea.Origin;

/// Explicit byte contract, excluding the varlena header. Hooks must return
/// storage valid in CurrentMemoryContext, never a local frame.
pub const StorageLayout = struct {
    length: ?u16,
    alignment: enum(u8) { char = 'c', short = 's', int = 'i', double = 'd' },
};

pub fn Custom(comptime id: named.Identity, comptime Codec: type) type {
    comptime id.validate();
    return struct {
        value: Codec.Value,
        origin: Origin = .argument,
        // Exact library allocation, even if Value hides or slices its input.
        backing: []const u8 = &.{},
        pub const identity = id;
        pub const CodecType = Codec;
        const Self = @This();

        pub fn resolveType() !pg.Oid {
            const layout = Codec.storage;
            if (layout.length) |length| {
                if (length == 0 or length > std.math.maxInt(i16)) return error.SqlTypeMismatch;
            } else if (layout.alignment != .int and layout.alignment != .double) return error.SqlTypeMismatch;
            const oid = try named.resolve(id, pg.TYPTYPE_BASE);
            try named.validateStorage(oid, if (layout.length) |length| @intCast(length) else -1, @backingInt(layout.alignment));
            return oid;
        }

        /// Independent encode/decode promotion while the source is still live.
        pub fn copy(self: Self) !Self {
            _ = try resolveType();
            const destination = pg.CurrentMemoryContext;
            var scratch = try mem.createTempAllocSet("pgzx custom copy", .{ .parent = destination });
            defer scratch.deinit();
            const bytes = try callChecked([]const u8, Codec.encode, .{self.value});
            try checkLength(Self, bytes.len);
            var bound = mem.MemoryContextAllocator.init(destination, .{});
            const backing = try bound.allocator().dupe(u8, bytes);
            errdefer bound.allocator().free(backing);
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            return .{ .value = try callChecked(Codec.Value, Codec.decode, .{backing}), .origin = .{ .context = destination }, .backing = backing };
        }
    };
}

/// Validated DDL layout; runtime catalog validation stays in resolveType.
pub fn storageLayout(comptime T: type) StorageLayout {
    const layout: StorageLayout = T.CodecType.storage;
    if (layout.length) |length| {
        if (length == 0 or length > std.math.maxInt(i16)) @compileError("pgzx.sql: invalid custom storage layout");
    } else if (layout.alignment != .int and layout.alignment != .double) @compileError("pgzx.sql: invalid custom storage layout");
    return layout;
}

/// Shared native callbacks, lazy so metadata consumers never analyze hooks.
pub fn io(comptime T: type) type {
    if ((codec.describe(T) orelse @compileError("sql.baseType requires sql.Custom")).kind != .custom)
        @compileError("sql.baseType requires sql.Custom");
    return struct {
        pub fn input(text: codec.CString, fcinfo: pg.FunctionCallInfo) !T {
            if (!fcinfo.*.flinfo.*.fn_strict) return error.SqlTypeMismatch;
            return .{ .value = try T.CodecType.parse(text.value), .origin = .{ .context = pg.CurrentMemoryContext } };
        }
        pub fn output(value: T, fcinfo: pg.FunctionCallInfo) !codec.CString {
            if (!fcinfo.*.flinfo.*.fn_strict) return error.SqlTypeMismatch;
            return .{ .value = try T.CodecType.format(value.value) };
        }
    };
}

/// Export shell-type I/O through the ordinary checked scalar boundary. SQL
/// remains responsible for CREATE TYPE and the two STRICT declarations.
pub inline fn baseType(comptime T: type, comptime input_name: []const u8, comptime output_name: []const u8) void {
    const IO = io(T);
    @import("function.zig").function(input_name, IO.input);
    @import("function.zig").function(output_name, IO.output);
}

fn checkLength(comptime T: type, length: usize) !void {
    if (T.CodecType.storage.length) |expected| {
        if (length != expected) return error.InvalidCustomLength;
    } else _ = try varlena.checkedSize(length);
}

pub fn read(comptime T: type, value: pg.Datum, storage: codec.Storage) !T {
    if (value == 0) return error.SqlTypeMismatch;
    const old = if (storage == .borrowed) pg.MemoryContextSwitchTo(storage.borrowed) else pg.CurrentMemoryContext;
    defer _ = pg.MemoryContextSwitchTo(old);
    const flat: ?*pg.struct_varlena = if (T.CodecType.storage.length == null) try varlena.detoastPacked(value) else null;
    defer if (storage == .copy) {
        if (flat) |p| if (@intFromPtr(p) != value) pg.pfree(p);
    };
    const source = if (comptime T.CodecType.storage.length) |length| @as([*]const u8, @ptrFromInt(value))[0..length] else varlena.payload(flat.?);
    try checkLength(T, source.len);
    if (storage == .copy) {
        // Decode in the destination with independent backing: Value may itself
        // contain slices into the bytes supplied to the hook.
        var bound = mem.MemoryContextAllocator.init(storage.copy, .{});
        const backing = try bound.allocator().dupe(u8, source);
        errdefer bound.allocator().free(backing);
        const previous = pg.MemoryContextSwitchTo(storage.copy);
        defer _ = pg.MemoryContextSwitchTo(previous);
        return .{ .value = try callChecked(T.CodecType.Value, T.CodecType.decode, .{backing}), .origin = .{ .context = storage.copy }, .backing = backing };
    }
    return .{ .value = try callChecked(T.CodecType.Value, T.CodecType.decode, .{source}), .origin = if (storage == .borrowed) .borrowed else .argument };
}

pub fn write(comptime T: type, value: T, destination: pg.MemoryContext) !pg.Datum {
    // Do not call user hooks or touch expired bytes on the rejected path.
    if (value.origin == .borrowed) return error.BorrowedResult;
    const bytes = try callChecked([]const u8, T.CodecType.encode, .{value.value});
    try checkLength(T, bytes.len);
    if (T.CodecType.storage.length == null) return @intFromPtr(try varlena.make(destination, bytes));
    var bound = mem.MemoryContextAllocator.init(destination, .{});
    const alignment: std.mem.Alignment = switch (T.CodecType.storage.alignment) {
        .char => .@"1",
        .short => .@"2",
        .int => .@"4",
        .double => .@"8",
    };
    const backing = try bound.allocator().alignedAlloc(u8, alignment, bytes.len);
    @memcpy(backing, bytes);
    return @intFromPtr(backing.ptr);
}
