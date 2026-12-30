const std = @import("std");
const pg = @import("pgzx_pgsys");
const varlena = @import("varlena.zig");

/// Packed bytea base and its storage lifetime. Context markers cannot detect
/// stale pointers: promote a short-lived value before closing its frame.
/// Borrowed views must be copied while live and cannot be returned as SQL results.
pub const Bytea = struct {
    ptr: *const pg.struct_varlena,
    origin: Origin,

    pub const Origin = union(enum) {
        argument,
        context: pg.MemoryContext,
        borrowed,
    };

    pub fn fromSlice(bytes_in: []const u8) !Bytea {
        const ctx = pg.CurrentMemoryContext;
        return .{ .ptr = try varlena.make(ctx, bytes_in), .origin = .{ .context = ctx } };
    }

    pub fn bytes(self: Bytea) []const u8 {
        return varlena.payload(self.ptr);
    }

    pub fn dupe(self: Bytea, allocator: std.mem.Allocator) ![]u8 {
        return allocator.dupe(u8, self.bytes());
    }
};
