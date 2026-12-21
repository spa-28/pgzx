const std = @import("std");
const pg = @import("pgzx_pgsys");
const datum = @import("../datum.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");
const varlena = @import("varlena.zig");
const Bytea = @import("bytea.zig").Bytea;
const uuid = @import("uuid.zig");
const Uuid = uuid.Uuid;

pub const Oid = struct { value: pg.Oid };
pub const Char = struct { value: u8 };
pub const Name = struct { value: []const u8 };
pub const CString = struct { value: [:0]const u8 };

pub const Kind = enum {
    primitive,
    text,
    bytea,
    uuid,
    oid,
    name,
    char,
    cstring,
    void_result,
};

pub const Descriptor = struct {
    name: []const u8,
    oid: pg.Oid,
    nullable: bool,
    kind: Kind,
};

const mappings = .{
    .{ bool, "boolean", pg.BOOLOID, Kind.primitive },
    .{ i16, "smallint", pg.INT2OID, Kind.primitive },
    .{ i32, "integer", pg.INT4OID, Kind.primitive },
    .{ i64, "bigint", pg.INT8OID, Kind.primitive },
    .{ f32, "real", pg.FLOAT4OID, Kind.primitive },
    .{ f64, "double precision", pg.FLOAT8OID, Kind.primitive },
    .{ []const u8, "text", pg.TEXTOID, Kind.text },
    .{ Bytea, "bytea", pg.BYTEAOID, Kind.bytea },
    .{ Uuid, "uuid", pg.UUIDOID, Kind.uuid },
    .{ Oid, "oid", pg.OIDOID, Kind.oid },
    .{ Char, "\"char\"", pg.CHAROID, Kind.char },
    .{ Name, "name", pg.NAMEOID, Kind.name },
    .{ CString, "cstring", pg.CSTRINGOID, Kind.cstring },
    .{ void, "void", pg.VOIDOID, Kind.void_result },
};

pub fn describe(comptime T: type) ?Descriptor {
    const optional = @typeInfo(T) == .optional;
    const Base = if (optional) @typeInfo(T).optional.child else T;
    if (optional and Base == void) return null;
    inline for (mappings) |m| {
        if (Base == m[0]) return .{ .name = m[1], .oid = m[2], .nullable = optional, .kind = m[3] };
    }
    return null;
}

pub const Storage = union(enum) {
    copy: pg.MemoryContext,
    // Rows enters this context during decode and owns it until next/deinit.
    borrowed: pg.MemoryContext,
    argument,
};

pub fn accepts(comptime T: type, actual: pg.Oid) !bool {
    const expected = (comptime describe(T) orelse
        @compileError("unsupported SQL scalar type: " ++ @typeName(T))).oid;
    if (actual == pg.InvalidOid) return false;
    if (actual == expected) return true;
    return (try err.wrap(pg.getBaseType, .{actual})) == expected;
}

pub fn decode(comptime T: type, nd: pg.NullableDatum, actual: pg.Oid, storage: Storage) !T {
    if (!try accepts(T, actual)) return error.SqlTypeMismatch;
    if (nd.isnull) {
        if (comptime @typeInfo(T) == .optional) return null;
        return error.UnexpectedNullValue;
    }
    const Base = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    return try decodeValue(Base, nd.value, storage);
}

fn decodeValue(comptime Base: type, value: pg.Datum, storage: Storage) !Base {
    return switch (comptime describe(Base).?.kind) {
        .primitive => datum.fromDatum(Base, value, false),
        .oid => .{ .value = pg.DatumGetObjectId(value) },
        .char => .{ .value = pg.DatumGetChar(value) },
        .text => blk: {
            if (value == 0) return error.SqlTypeMismatch;
            const flat = try varlena.detoastPacked(value);
            defer if (storage == .copy and @intFromPtr(flat) != value) pg.pfree(flat);
            break :blk try storeBytes(varlena.payload(flat), storage);
        },
        .bytea => blk: {
            if (value == 0) return error.SqlTypeMismatch;
            const flat = try varlena.detoastPacked(value);
            defer if (storage == .copy and @intFromPtr(flat) != value) pg.pfree(flat);
            break :blk switch (storage) {
                .argument => .{ .ptr = flat, .origin = .argument },
                .borrowed => .{ .ptr = flat, .origin = .borrowed },
                .copy => |destination| .{
                    .ptr = try varlena.make(destination, varlena.payload(flat)),
                    .origin = .{ .context = destination },
                },
            };
        },
        .uuid => try uuid.read(value),
        .name => blk: {
            if (value == 0) return error.SqlTypeMismatch;
            break :blk .{ .value = try storeBytes(try datum.getDatumNameZ(value), storage) };
        },
        .cstring => blk: {
            if (value == 0) return error.SqlTypeMismatch;
            const source = try datum.getDatumCStringZ(value);
            break :blk .{ .value = switch (storage) {
                .copy => |destination| copied: {
                    var bound = mem.MemoryContextAllocator.init(destination, .{});
                    break :copied try bound.allocator().dupeSentinel(u8, source, 0);
                },
                .argument, .borrowed => source,
            } };
        },
        .void_result => @compileError("void cannot be a SQL column: " ++ @typeName(Base)),
    };
}

pub fn encode(comptime T: type, value: T, declared: pg.Oid, destination: pg.MemoryContext) !pg.NullableDatum {
    const d = comptime describe(T) orelse @compileError("unsupported SQL scalar type: " ++ @typeName(T));
    // Results cannot bypass a domain's constraints, even for NULL.
    if (declared != d.oid) return error.SqlTypeMismatch;
    if (comptime @typeInfo(T) == .optional) {
        return encode(@typeInfo(T).optional.child, value orelse return .{ .value = 0, .isnull = true }, declared, destination);
    } else {
        const old = pg.MemoryContextSwitchTo(destination);
        defer _ = pg.MemoryContextSwitchTo(old);
        const encoded = switch (d.kind) {
            .primitive, .void_result => return datum.toNullableDatum(value),
            .oid => pg.ObjectIdGetDatum(value.value),
            .char => try datum.sliceToDatumChar(&.{value.value}),
            .text => blk: {
                try validateText(value);
                break :blk @intFromPtr(try varlena.make(destination, value));
            },
            .bytea => blk: {
                // Reject views before touching their possibly invalidated base.
                const base = switch (value.origin) {
                    .borrowed => return error.BorrowedResult,
                    .argument => value.ptr,
                    .context => |context| if (context == destination)
                        value.ptr
                    else
                        try varlena.make(destination, value.bytes()),
                };
                break :blk @intFromPtr(base);
            },
            .uuid => try uuid.write(value, destination),
            .name => blk: {
                try validateText(value.value);
                break :blk try datum.sliceToDatumName(value.value);
            },
            .cstring => blk: {
                try validateText(value.value);
                // The low-level sentinel converter borrows; a SQL result must copy.
                break :blk try datum.sliceToDatumCString(value.value);
            },
        };
        return .{ .value = encoded, .isnull = false };
    }
}

fn validateText(bytes: []const u8) !void {
    _ = try varlena.checkedSize(bytes.len);
    if (std.mem.findScalar(u8, bytes, 0) != null) return error.InvalidSqlText;
    if (bytes.len != 0 and !try err.wrap(pg.pg_verify_mbstr, .{ pg.GetDatabaseEncoding(), bytes.ptr, @as(c_int, @intCast(bytes.len)), true }))
        return error.InvalidSqlText;
}

fn storeBytes(source: []const u8, storage: Storage) ![]const u8 {
    return switch (storage) {
        .copy => |destination| blk: {
            var bound = mem.MemoryContextAllocator.init(destination, .{});
            break :blk try bound.allocator().dupe(u8, source);
        },
        .argument, .borrowed => source,
    };
}
