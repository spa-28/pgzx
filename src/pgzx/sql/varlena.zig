const pg = @import("pgzx_pgsys");
const err = @import("../err.zig");
const varatt = @import("../varatt.zig");
const mem = @import("../mem.zig");

pub fn checkedSize(len: usize) !usize {
    if (len > pg.MaxAllocSize - varatt.VARHDRSZ) return error.SqlValueTooLarge;
    return len + varatt.VARHDRSZ;
}

pub fn make(destination: pg.MemoryContext, bytes: []const u8) !*pg.struct_varlena {
    const total = try checkedSize(bytes.len);
    var bound = mem.MemoryContextAllocator.init(destination, .{});
    const buf = try bound.allocator().alignedAlloc(u8, .@"4", total);
    varatt.SET_VARSIZE(buf.ptr, total);
    @memcpy(buf[varatt.VARHDRSZ..], bytes);
    return @ptrCast(buf.ptr);
}

/// May allocate in CurrentMemoryContext; keep that storage alive while borrowing.
pub fn detoastPacked(d: pg.Datum) !*pg.struct_varlena {
    const p: [*c]pg.struct_varlena = @ptrFromInt(d);
    const flat = try err.wrap(pg.pg_detoast_datum_packed, .{p});
    if (flat == null) return error.SqlTypeMismatch;
    return @ptrCast(flat);
}

pub fn payload(p: *const pg.struct_varlena) []const u8 {
    return varatt.VARDATA_ANY(p)[0..varatt.VARSIZE_ANY_EXHDR(p)];
}
