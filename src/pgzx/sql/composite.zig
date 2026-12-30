const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const named = @import("named.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");
const Origin = @import("bytea.zig").Bytea.Origin;

/// One exactly qualified PostgreSQL composite, not a positional result row.
/// Borrowed fields expire with their row; copy while live to retain them.
pub fn Composite(comptime id: named.Identity, comptime Row: type) type {
    comptime {
        id.validate();
        if (@typeInfo(Row) != .@"struct" or @typeInfo(Row).@"struct".is_tuple)
            @compileError("sql.Composite requires a named row struct");
        const info = @typeInfo(Row).@"struct";
        for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
            const d = codec.describe(F) orelse @compileError("unsupported sql.Composite field: " ++ name);
            if (attrs.@"comptime" or d.kind == .void_result or d.kind == .cstring)
                @compileError("unsupported sql.Composite field: " ++ name);
        }
    }
    return struct {
        value: Row,
        origin: Origin = .argument,
        pub const identity = id;
        pub const RowType = Row;
        const Self = @This();

        pub fn resolveType() !pg.Oid {
            const oid = try named.resolve(id, pg.TYPTYPE_COMPOSITE);
            const info = @typeInfo(Row).@"struct";
            var names: [info.field_names.len][*:0]const u8 = undefined;
            var oids: [info.field_names.len]pg.Oid = undefined;
            inline for (info.field_names, info.field_types, 0..) |name, F, i| {
                names[i] = name ++ "\x00";
                oids[i] = try codec.resolve(F);
            }
            if (!try err.wrap(pg.pgzx_composite_validate, .{ oid, @as(c_int, @intCast(names.len)), &names, &oids }))
                return error.SqlTypeMismatch;
            return oid;
        }

        /// Deep copy in CurrentMemoryContext, including optional nested values.
        pub fn copy(self: Self) !Self {
            const destination = pg.CurrentMemoryContext;
            var result: Self = .{ .value = undefined, .origin = .{ .context = destination } };
            const info = @typeInfo(Row).@"struct";
            var initialized: usize = 0;
            errdefer inline for (info.field_names, info.field_types, 0..) |name, F, i| {
                if (i < initialized) codec.releaseValue(F, @field(result.value, name), .{ .copy = destination });
            };
            inline for (info.field_names, info.field_types) |name, F| {
                @field(result.value, name) = try codec.copyValue(F, @field(self.value, name), destination);
                initialized += 1;
            }
            return result;
        }
    };
}

pub fn read(comptime T: type, value: pg.Datum, storage: codec.Storage) !T {
    if (value == 0) return error.SqlTypeMismatch;
    if (storage == .copy) {
        var scratch = try mem.createTempAllocSet("pgzx composite read", .{ .parent = pg.CurrentMemoryContext });
        defer scratch.deinit();
        return readFields(T, value, storage);
    }
    const old = if (storage == .borrowed) pg.MemoryContextSwitchTo(storage.borrowed) else pg.CurrentMemoryContext;
    defer _ = pg.MemoryContextSwitchTo(old);
    return readFields(T, value, storage);
}

fn readFields(comptime T: type, value: pg.Datum, storage: codec.Storage) !T {
    const info = @typeInfo(T.RowType).@"struct";
    var values: [info.field_names.len]pg.Datum = undefined;
    var nulls: [info.field_names.len]bool = undefined;
    const oid = try codec.resolve(T);
    if (!try err.wrap(pg.pgzx_composite_deform, .{ value, oid, @as(c_int, @intCast(values.len)), &values, &nulls }))
        return error.SqlTypeMismatch;
    var result: T = .{ .value = undefined, .origin = switch (storage) {
        .copy => |context| .{ .context = context },
        .borrowed => .borrowed,
        .argument => .argument,
    } };
    const nested = if (comptime codec.hasCustomCodec(T)) try codec.NestedOids(T).capture();
    var initialized: usize = 0;
    errdefer inline for (info.field_names, info.field_types, 0..) |name, F, i| {
        if (i < initialized) codec.releaseValue(F, @field(result.value, name), storage);
    };
    inline for (info.field_names, info.field_types, 0..) |name, F, i| {
        @field(result.value, name) = try codec.decode(F, .{ .value = values[i], .isnull = nulls[i] }, try codec.resolve(F), storage);
        initialized += 1;
        // A custom decoder may run DDL. Keep the original tuple's identities
        // through the last field, including when a subsequent field is NULL.
        if (comptime codec.hasCustomCodec(F)) {
            if (try codec.resolve(T) != oid) return error.SqlTypeMismatch;
            try nested.validate();
        }
    }
    return result;
}

pub fn write(comptime T: type, value: T, destination: pg.MemoryContext) !pg.Datum {
    if (value.origin == .borrowed) return error.BorrowedResult;
    const oid = try codec.resolve(T);
    const info = @typeInfo(T.RowType).@"struct";
    var scratch = try mem.createTempAllocSet("pgzx composite write", .{ .parent = destination });
    defer scratch.deinit();
    const nested = if (comptime codec.hasCustomCodec(T)) try codec.NestedOids(T).capture();
    var values: [info.field_names.len]pg.Datum = undefined;
    var nulls: [info.field_names.len]bool = undefined;
    inline for (info.field_names, info.field_types, 0..) |name, F, i| {
        const nd = try codec.encode(F, @field(value.value, name), try codec.resolve(F), scratch.context());
        // Native formation uses the current descriptor. Reject DDL before
        // encoding another field or handing old Datums to that descriptor.
        if (comptime codec.hasCustomCodec(F)) {
            if (try codec.resolve(T) != oid) return error.SqlTypeMismatch;
            try nested.validate();
        }
        values[i] = nd.value;
        nulls[i] = nd.isnull;
    }
    const native = try err.wrap(pg.pgzx_composite_form, .{ oid, @as(c_int, @intCast(values.len)), &values, &nulls });
    if (native == 0) return error.SqlTypeMismatch;
    const old = pg.MemoryContextSwitchTo(destination);
    defer _ = pg.MemoryContextSwitchTo(old);
    return @intFromPtr(try err.wrap(pg.pg_detoast_datum_copy, .{@as(*pg.struct_varlena, @ptrFromInt(native))}));
}
