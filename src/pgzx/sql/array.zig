const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");
const varlena = @import("varlena.zig");
const varatt = @import("../varatt.zig");
const Origin = @import("bytea.zig").Bytea.Origin;

/// One PostgreSQL array, with row-major elements and explicit SQL NULLs.
/// init borrows its slices. Argument views live for the call; row views live
/// until next/deinit. Copy while live to retain shape and all nested references.
pub fn Array(comptime T: type) type {
    comptime {
        if (@typeInfo(T) == .optional)
            @compileError("sql.Array element must not be optional; elements already contain SQL NULLs");
        const d = codec.describe(T) orelse @compileError("unsupported sql.Array scalar element: " ++ @typeName(T));
        if (d.kind == .array)
            @compileError("sql.Array element must be a scalar, not a nested array");
        if (d.kind == .void_result or d.kind == .cstring)
            @compileError("sql.Array does not support void or cstring elements: " ++ @typeName(T));
    }
    return struct {
        dimensions: []const i32,
        lower_bounds: []const i32,
        elements: []const ?T,
        origin: Origin = .argument,

        pub const Element = T;
        const Self = @This();

        pub fn init(dimensions: []const i32, lower_bounds: []const i32, elements: []const ?T) !Self {
            try checkElementCount(T, elements.len);
            const count = try shapeCount(dimensions, lower_bounds);
            if (count != elements.len) return error.InvalidArrayShape;
            // PostgreSQL canonicalizes any zero-length axis to a 0-D empty.
            return .{
                .dimensions = if (count == 0) &.{} else dimensions,
                .lower_bounds = if (count == 0) &.{} else lower_bounds,
                .elements = elements,
            };
        }

        /// Independent shape and scalar values in CurrentMemoryContext.
        /// As with Bytea, copying an already expired view is not supported.
        pub fn copy(self: Self) !Self {
            const checked = try Self.init(self.dimensions, self.lower_bounds, self.elements);
            const allocator = mem.PGCurrentContextAllocator;
            const elements = try allocator.alloc(?T, checked.elements.len);
            errdefer allocator.free(elements);
            const destination = pg.CurrentMemoryContext;
            for (checked.elements, elements) |value, *out| {
                out.* = if (value) |v| try copyElement(T, v, destination) else null;
            }
            var bound = mem.MemoryContextAllocator.init(destination, .{});
            const dimensions = try bound.allocator().dupe(i32, checked.dimensions);
            errdefer bound.allocator().free(dimensions);
            return .{
                .dimensions = dimensions,
                .lower_bounds = try bound.allocator().dupe(i32, checked.lower_bounds),
                .elements = elements,
                .origin = .{ .context = destination },
            };
        }
    };
}

fn checkElementCount(comptime T: type, count: usize) !void {
    if (count > pg.MaxArraySize or count > pg.MaxAllocSize / @sizeOf(?T))
        return error.SqlValueTooLarge;
}

fn shapeCount(dimensions: []const i32, lower_bounds: []const i32) !usize {
    // Check lengths before slicing, narrowing or touching caller memory.
    if (dimensions.len > pg.MAXDIM) return error.SqlValueTooLarge;
    if (dimensions.len != lower_bounds.len) return error.InvalidArrayShape;
    var count: usize = if (dimensions.len == 0) 0 else 1;
    for (dimensions, lower_bounds) |dimension, lower| {
        if (dimension < 0) return error.InvalidArrayShape;
        _ = std.math.add(i32, dimension, lower) catch return error.SqlValueTooLarge;
        count = std.math.mul(usize, count, @intCast(dimension)) catch return error.SqlValueTooLarge;
        if (count > std.math.maxInt(i32)) return error.SqlValueTooLarge;
    }
    if (count > pg.MaxArraySize) return error.SqlValueTooLarge;
    return count;
}

fn copyElement(comptime T: type, value: T, destination: pg.MemoryContext) !T {
    var bound = mem.MemoryContextAllocator.init(destination, .{});
    return switch (comptime codec.describe(T).?.kind) {
        .text => try bound.allocator().dupe(u8, value),
        .name => .{ .value = try bound.allocator().dupe(u8, value.value) },
        .bytea => .{ .ptr = try varlena.make(destination, value.bytes()), .origin = .{ .context = destination } },
        .native_reference => blk: {
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            break :blk try value.copy();
        },
        .primitive, .uuid, .temporal, .oid, .char => value,
        else => unreachable,
    };
}

pub fn read(comptime T: type, value: pg.Datum, storage: codec.Storage) !Array(T) {
    if (value == 0) return error.SqlTypeMismatch;
    if (storage == .copy) {
        // Detoasted data and deconstruction buffers must not accumulate in SPI
        // work, and must never be freed via an interior element pointer.
        var scratch = try mem.createTempAllocSet("pgzx array read", .{ .parent = pg.CurrentMemoryContext });
        defer scratch.deinit();
        return readFlat(T, value, storage);
    }
    const old = if (storage == .borrowed) pg.MemoryContextSwitchTo(storage.borrowed) else pg.CurrentMemoryContext;
    defer _ = pg.MemoryContextSwitchTo(old);
    return readFlat(T, value, storage);
}

fn readFlat(comptime T: type, value: pg.Datum, storage: codec.Storage) !Array(T) {
    // Never use packed detoast: the native array routines require alignment.
    const flat = try err.wrap(pg.pg_detoast_datum, .{@as([*c]pg.struct_varlena, @ptrFromInt(value))});
    if (flat == null or varatt.VARSIZE_ANY(flat) < @sizeOf(pg.ArrayType)) return error.InvalidArrayShape;
    const native: *pg.ArrayType = @ptrCast(@alignCast(flat));
    const oid = comptime codec.describe(T).?.oid;
    if (pg.ARR_ELEMTYPE(native) != oid) return error.SqlTypeMismatch;
    const ndims = pg.ARR_NDIM(native);
    if (ndims < 0 or ndims > pg.MAXDIM) return error.InvalidArrayShape;
    const n: usize = @intCast(ndims);
    if (varatt.VARSIZE_ANY(flat) < @sizeOf(pg.ArrayType) + 2 * n * @sizeOf(i32)) return error.InvalidArrayShape;
    const dimensions = pg.ARR_DIMS(native)[0..n];
    const lower_bounds = pg.pgzx_array_lower_bounds(native)[0..n];
    const count = try shapeCount(dimensions, lower_bounds);
    try checkElementCount(T, count);
    const overhead = pg.pgzx_array_overhead(ndims, @intCast(count), pg.ARR_HASNULL(native));
    const offset = pg.pgzx_array_data_offset(native);
    if (overhead > varatt.VARSIZE_ANY(flat) or offset < overhead or offset > varatt.VARSIZE_ANY(flat))
        return error.InvalidArrayShape;
    const layout = try Layout.get(oid);
    var datums: [*c]pg.Datum = null;
    var nulls: [*c]bool = null;
    var nelems: c_int = 0;
    defer if (datums != null) pg.pfree(datums);
    defer if (nulls != null) pg.pfree(nulls);
    try err.wrap(pg.deconstruct_array, .{ native, oid, layout.len, layout.byval, layout.alignment, &datums, &nulls, &nelems });
    if (nelems < 0 or @as(usize, @intCast(nelems)) != count) return error.InvalidArrayShape;
    const destination = if (storage == .copy) storage.copy else pg.CurrentMemoryContext;
    var bound = mem.MemoryContextAllocator.init(destination, .{});
    const elements = try bound.allocator().alloc(?T, count);
    errdefer bound.allocator().free(elements);
    for (elements, 0..) |*element, i|
        element.* = try codec.decode(?T, .{ .value = datums[i], .isnull = nulls[i] }, oid, storage);
    const dims = try bound.allocator().dupe(i32, if (count == 0) &.{} else dimensions);
    errdefer bound.allocator().free(dims);
    return .{
        .dimensions = dims,
        .lower_bounds = try bound.allocator().dupe(i32, if (count == 0) &.{} else lower_bounds),
        .elements = elements,
        .origin = switch (storage) {
            .copy => |context| .{ .context = context },
            .borrowed => .borrowed,
            .argument => .argument,
        },
    };
}

pub fn write(comptime T: type, value: Array(T), destination: pg.MemoryContext) !pg.Datum {
    // Check the outer lifetime before dereferencing even shape storage. Element
    // reference lifetimes are separately enforced by the shared scalar codec.
    if (value.origin == .borrowed) return error.BorrowedResult;
    const checked = try Array(T).init(value.dimensions, value.lower_bounds, value.elements);
    const oid = comptime codec.describe(T).?.oid;
    if (checked.elements.len == 0) return @intFromPtr(try err.wrap(pg.construct_empty_array, .{oid}));
    const layout = try Layout.get(oid);
    var scratch = try mem.createTempAllocSet("pgzx array write", .{ .parent = destination });
    defer scratch.deinit();
    const datums = try scratch.allocator().alloc(pg.Datum, checked.elements.len);
    const nulls = try scratch.allocator().alloc(bool, checked.elements.len);
    for (checked.elements, 0..) |element, i| {
        const nd = try codec.encode(?T, element, oid, scratch.current.context());
        datums[i] = nd.value;
        nulls[i] = nd.isnull;
    }
    // construct_md_array may detoast individual packed elements. Keep those
    // expansions with all other transient buffers, then copy only the result.
    const native = try err.wrap(pg.construct_md_array, .{
        datums.ptr,                         nulls.ptr,                            @as(c_int, @intCast(checked.dimensions.len)),
        @constCast(checked.dimensions.ptr), @constCast(checked.lower_bounds.ptr), oid,
        layout.len,                         layout.byval,                         layout.alignment,
    });
    const old = pg.MemoryContextSwitchTo(destination);
    defer _ = pg.MemoryContextSwitchTo(old);
    return @intFromPtr(try err.wrap(pg.pg_detoast_datum_copy, .{@as(*pg.struct_varlena, @ptrCast(native))}));
}

const Layout = struct {
    len: i16,
    byval: bool,
    alignment: u8,

    fn get(oid: pg.Oid) !Layout {
        var self: Layout = undefined;
        try err.wrap(pg.get_typlenbyvalalign, .{ oid, &self.len, &self.byval, &self.alignment });
        return self;
    }
};
