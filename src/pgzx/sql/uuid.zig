const std = @import("std");
const pg = @import("pgzx_pgsys");
const mem = @import("../mem.zig");

pub const Uuid = extern struct {
    bytes: [16]u8,
};

comptime {
    std.debug.assert(@sizeOf(Uuid) == 16);
}

pub fn read(d: pg.Datum) !Uuid {
    if (d == 0) return error.SqlTypeMismatch;
    const p: *const [16]u8 = @ptrFromInt(d);
    return .{ .bytes = p.* };
}

pub fn write(value: Uuid, destination: pg.MemoryContext) !pg.Datum {
    var bound = mem.MemoryContextAllocator.init(destination, .{});
    const out = try bound.allocator().create(Uuid);
    out.* = value;
    return @intFromPtr(out);
}
