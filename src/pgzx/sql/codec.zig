const std = @import("std");
const pg = @import("pgzx_pgsys");
const datum = @import("../datum.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");
const varlena = @import("varlena.zig");
const Bytea = @import("bytea.zig").Bytea;
const uuid = @import("uuid.zig");
const Uuid = uuid.Uuid;
const values = @import("values.zig");
const array = @import("array.zig");
const named = @import("named.zig");
const composite = @import("composite.zig");
const custom = @import("custom.zig");
const validateText = values.validateText;

pub const Oid = struct { value: pg.Oid };
pub const Char = struct { value: u8 };
pub const Name = struct { value: []const u8 };
pub const CString = struct { value: [:0]const u8 };

pub const Kind = enum {
    primitive,
    text,
    bytea,
    uuid,
    native_reference,
    temporal,
    interval,
    network,
    array,
    named_enum,
    named_composite,
    custom,
    oid,
    name,
    char,
    cstring,
    void_result,
};

pub const Descriptor = struct {
    name: []const u8,
    // Builtin metadata only. Named types (including their arrays) must resolve.
    oid: pg.Oid,
    nullable: bool,
    kind: Kind,
    identity: ?named.Identity = null,
    element_kind: ?Kind = null,
    // Carry the codec's validator with its descriptor. Resolution is the single
    // pre-NULL gate, also for future codecs with structural/layout validation.
    resolver: ?*const fn () anyerror!pg.Oid = null,

    pub fn resolve(self: Descriptor) !pg.Oid {
        if (self.resolver) |resolveType| return resolveType();
        if (self.identity != null or self.oid == pg.InvalidOid) return error.SqlTypeMismatch;
        return self.oid;
    }

    pub fn sameType(a: Descriptor, b: Descriptor) bool {
        if (a.kind != b.kind or a.element_kind != b.element_kind) return false;
        if (a.identity) |identity| return if (b.identity) |other| identity.sameType(other) else false;
        return b.identity == null and a.oid == b.oid;
    }
};

// Zig type, SQL spelling, scalar OID, kind, array OID, exact catalog names.
// DDL identity comparison shares this table with the native builtin codecs.
const mappings = .{
    .{ bool, "boolean", pg.BOOLOID, Kind.primitive, pg.BOOLARRAYOID, "bool", "_bool" },
    .{ i16, "smallint", pg.INT2OID, Kind.primitive, pg.INT2ARRAYOID, "int2", "_int2" },
    .{ i32, "integer", pg.INT4OID, Kind.primitive, pg.INT4ARRAYOID, "int4", "_int4" },
    .{ i64, "bigint", pg.INT8OID, Kind.primitive, pg.INT8ARRAYOID, "int8", "_int8" },
    .{ f32, "real", pg.FLOAT4OID, Kind.primitive, pg.FLOAT4ARRAYOID, "float4", "_float4" },
    .{ f64, "double precision", pg.FLOAT8OID, Kind.primitive, pg.FLOAT8ARRAYOID, "float8", "_float8" },
    .{ []const u8, "text", pg.TEXTOID, Kind.text, pg.TEXTARRAYOID, "text", "_text" },
    .{ Bytea, "bytea", pg.BYTEAOID, Kind.bytea, pg.BYTEAARRAYOID, "bytea", "_bytea" },
    .{ Uuid, "uuid", pg.UUIDOID, Kind.uuid, pg.UUIDARRAYOID, "uuid", "_uuid" },
    .{ values.Jsonb, "jsonb", pg.JSONBOID, Kind.native_reference, pg.JSONBARRAYOID, "jsonb", "_jsonb" },
    .{ values.Numeric, "numeric", pg.NUMERICOID, Kind.native_reference, pg.NUMERICARRAYOID, "numeric", "_numeric" },
    .{ values.Date, "date", pg.DATEOID, Kind.temporal, pg.DATEARRAYOID, "date", "_date" },
    .{ values.Time, "time without time zone", pg.TIMEOID, Kind.temporal, pg.TIMEARRAYOID, "time", "_time" },
    .{ values.Timestamp, "timestamp without time zone", pg.TIMESTAMPOID, Kind.temporal, pg.TIMESTAMPARRAYOID, "timestamp", "_timestamp" },
    .{ values.TimestampTz, "timestamp with time zone", pg.TIMESTAMPTZOID, Kind.temporal, pg.TIMESTAMPTZARRAYOID, "timestamptz", "_timestamptz" },
    .{ values.Interval, "interval", pg.INTERVALOID, Kind.interval, pg.INTERVALARRAYOID, "interval", "_interval" },
    .{ values.Inet, "inet", pg.INETOID, Kind.network, pg.INETARRAYOID, "inet", "_inet" },
    .{ values.Cidr, "cidr", pg.CIDROID, Kind.network, pg.CIDRARRAYOID, "cidr", "_cidr" },
    .{ Oid, "oid", pg.OIDOID, Kind.oid, pg.OIDARRAYOID, "oid", "_oid" },
    .{ Char, "\"char\"", pg.CHAROID, Kind.char, pg.CHARARRAYOID, "char", "_char" },
    .{ Name, "name", pg.NAMEOID, Kind.name, pg.NAMEARRAYOID, "name", "_name" },
    .{ CString, "cstring", pg.CSTRINGOID, Kind.cstring, pg.InvalidOid, "cstring", "" },
    .{ void, "void", pg.VOIDOID, Kind.void_result, pg.InvalidOid, "void", "" },
};

/// Pure metadata lookup for exact pg_catalog identifiers, not SQL aliases or a
/// runtime resolver. Named runtime arrays still resolve via named.arrayType.
pub fn builtinCatalogOid(comptime name: []const u8, comptime is_array: bool) ?pg.Oid {
    inline for (mappings) |m| {
        if (std.mem.eql(u8, name, m[5])) return if (is_array)
            (if (m[4] != pg.InvalidOid) m[4] else null)
        else
            m[2];
        if (!is_array and m[4] != pg.InvalidOid and std.mem.eql(u8, name, m[6])) return m[4];
    }
    return null;
}

pub fn describe(comptime T: type) ?Descriptor {
    @setEvalBranchQuota(10000);
    const optional = @typeInfo(T) == .optional;
    const Base = if (optional) @typeInfo(T).optional.child else T;
    if (optional and Base == void) return null;
    inline for (mappings) |m| {
        if (Base == m[0]) return .{ .name = m[1], .oid = m[2], .nullable = optional, .kind = m[3] };
    }
    if (@typeInfo(Base) != .@"struct") return null;
    if (@hasDecl(Base, "identity") and @hasDecl(Base, "EnumType") and @TypeOf(Base.EnumType) == type) {
        if (Base == named.Enum(Base.identity, Base.EnumType)) return .{
            .name = Base.identity.name,
            .oid = pg.InvalidOid,
            .nullable = optional,
            .kind = .named_enum,
            .identity = Base.identity,
            .resolver = &Base.resolveType,
        };
    }
    if (@hasDecl(Base, "identity") and @hasDecl(Base, "RowType") and @TypeOf(Base.RowType) == type) {
        if (Base == composite.Composite(Base.identity, Base.RowType)) return .{
            .name = Base.identity.name,
            .oid = pg.InvalidOid,
            .nullable = optional,
            .kind = .named_composite,
            .identity = Base.identity,
            .resolver = &Base.resolveType,
        };
    }
    if (@hasDecl(Base, "identity") and @hasDecl(Base, "CodecType") and @TypeOf(Base.CodecType) == type) {
        if (Base == custom.Custom(Base.identity, Base.CodecType)) return .{
            .name = Base.identity.name,
            .oid = pg.InvalidOid,
            .nullable = optional,
            .kind = .custom,
            .identity = Base.identity,
            .resolver = &Base.resolveType,
        };
    }
    if (@hasDecl(Base, "Element") and @TypeOf(Base.Element) == type) {
        const element = comptime describe(Base.Element) orelse return null;
        if (element.kind == .array or element.kind == .void_result or element.kind == .cstring or element.nullable) return null;
        // Element only narrows lookup: exact type identity rejects impostors.
        if (Base != array.Array(Base.Element)) return null;
        var oid: pg.Oid = pg.InvalidOid;
        inline for (mappings) |m| {
            if (Base.Element == m[0]) oid = m[4];
        }
        const Resolver = struct {
            fn resolveType() !pg.Oid {
                // Resolve/validate the element even for a NULL or empty array.
                return named.arrayType(try resolve(Base.Element));
            }
        };
        return .{
            .name = element.name ++ "[]",
            .oid = oid,
            .nullable = optional,
            .kind = .array,
            .identity = element.identity,
            .element_kind = element.kind,
            .resolver = &Resolver.resolveType,
        };
    }
    return null;
}

/// Only custom encoders can run extension code while a result is being formed.
/// Include nested fields without adding catalog lookups to ordinary rows.
pub fn hasCustomEncoder(comptime T: type) bool {
    const Base = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    if (describe(Base)) |d| return switch (d.kind) {
        .custom => true,
        .array => hasCustomEncoder(Base.Element),
        .named_composite => hasCustomEncoder(Base.RowType),
        else => false,
    };
    for (@typeInfo(Base).@"struct".field_types) |Field| {
        if (hasCustomEncoder(Field)) return true;
    }
    return false;
}

// A result descriptor only pins its immediate column OIDs. ALTER TYPE can
// replace a named attribute further down without changing any parent OID.
fn nestedFields(comptime T: type) []const Descriptor {
    const Base = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    const scalar = describe(Base);
    const Row = if (scalar) |d| switch (d.kind) {
        .array => return nestedFields(Base.Element),
        .named_composite => Base.RowType,
        else => return &.{},
    } else Base;
    var result: []const Descriptor = &.{};
    for (@typeInfo(Row).@"struct".field_types) |F| {
        const field = describe(F).?;
        if (field.identity == null) continue;
        if (scalar != null) result = result ++ .{field};
        result = result ++ nestedFields(F);
    }
    return result;
}

/// Bind only the named fields hidden behind a composite, never across calls
/// to different SQL statements. Builtin-only rows need no storage or lookups.
pub fn NestedOids(comptime T: type) type {
    const fields = nestedFields(T);
    return struct {
        oids: [fields.len]pg.Oid,

        pub fn capture() !@This() {
            var result: @This() = undefined;
            inline for (fields, 0..) |d, i| result.oids[i] = try d.resolve();
            return result;
        }

        pub fn validate(self: *const @This()) !void {
            inline for (fields, 0..) |d, i| {
                if (self.oids[i] != try d.resolve()) return error.SqlTypeMismatch;
            }
        }
    };
}

pub fn resolve(comptime T: type) !pg.Oid {
    return (comptime describe(T) orelse @compileError("unsupported SQL scalar type: " ++ @typeName(T))).resolve();
}

pub const Storage = union(enum) {
    copy: pg.MemoryContext,
    // Rows enters this context during decode and owns it until next/deinit.
    borrowed: pg.MemoryContext,
    argument,
};

pub fn accepts(comptime T: type, actual: pg.Oid) !bool {
    const expected = try resolve(T);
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
        .native_reference => blk: {
            if (value == 0) return error.SqlTypeMismatch;
            const reference = Base{ .ptr = @ptrFromInt(value), .origin = .argument };
            if (storage == .copy) {
                const old = pg.MemoryContextSwitchTo(storage.copy);
                defer _ = pg.MemoryContextSwitchTo(old);
                break :blk try reference.copy();
            }
            // JSONB/Numeric access requires an ordinary, aligned varlena header.
            const flat = try err.wrap(pg.pg_detoast_datum, .{@constCast(reference.ptr)});
            break :blk .{ .ptr = @ptrCast(flat), .origin = if (storage == .borrowed) .borrowed else .argument };
        },
        .named_enum => try named.read(Base, value),
        .named_composite => try composite.read(Base, value, storage),
        .custom => try custom.read(Base, value, storage),
        .array => try array.read(Base.Element, value, storage),
        .temporal, .interval, .network => try Base.fromDatum(value),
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
    if (declared != try resolve(T)) return error.SqlTypeMismatch;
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
            .native_reference => blk: {
                // Reject views before touching their possibly invalidated base.
                const base = switch (value.origin) {
                    .borrowed => return error.BorrowedResult,
                    .argument => value.ptr,
                    .context => |context| if (context == destination) value.ptr else (try value.copy()).ptr,
                };
                break :blk @intFromPtr(base);
            },
            .named_enum => try named.write(value, declared),
            .named_composite => try composite.write(T, value, destination),
            .custom => try custom.write(T, value, destination),
            .array => try array.write(T.Element, value, destination),
            .temporal, .interval, .network => try value.toDatum(),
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

/// Deep ownership promotion while the source is live. Unlike encode, this may
/// read borrowed values; callers must copy before their row is advanced.
pub fn copyValue(comptime T: type, value: T, destination: pg.MemoryContext) !T {
    if (comptime @typeInfo(T) == .optional)
        return if (value) |v| try copyValue(@typeInfo(T).optional.child, v, destination) else null;
    var bound = mem.MemoryContextAllocator.init(destination, .{});
    return switch (comptime describe(T).?.kind) {
        .text => try bound.allocator().dupe(u8, value),
        .name => .{ .value = try bound.allocator().dupe(u8, value.value) },
        .cstring => .{ .value = try bound.allocator().dupeSentinel(u8, value.value, 0) },
        .bytea => .{ .ptr = try varlena.make(destination, value.bytes()), .origin = .{ .context = destination } },
        .native_reference, .array, .named_composite, .custom => blk: {
            const old = pg.MemoryContextSwitchTo(destination);
            defer _ = pg.MemoryContextSwitchTo(old);
            break :blk try value.copy();
        },
        .primitive, .uuid, .temporal, .interval, .network, .oid, .char, .named_enum => value,
        .void_result => @compileError("void cannot be copied as a SQL value"),
    };
}

/// Roll back a completed decode/copy child, never a caller's init/argument
/// value. Only copied references and library-allocated array/custom backing are
/// owned here; opaque allocations made by custom hooks remain context-owned.
/// No hooks or fallible backend calls may replace the error being unwound.
pub fn releaseValue(comptime T: type, value: T, storage: Storage) void {
    if (comptime @typeInfo(T) == .optional) {
        if (value) |v| releaseValue(@typeInfo(T).optional.child, v, storage);
        return;
    }
    const allocator = mem.PGCurrentContextAllocator;
    switch (comptime describe(T).?.kind) {
        .text => if (storage == .copy) {
            allocator.free(value);
        },
        .name, .cstring => if (storage == .copy) {
            allocator.free(value.value);
        },
        .bytea, .native_reference => if (storage == .copy) {
            pg.pfree(@constCast(value.ptr));
        },
        .custom => allocator.free(value.backing),
        .array => {
            for (value.elements) |element| releaseValue(?T.Element, element, storage);
            allocator.free(value.elements);
            allocator.free(value.dimensions);
            allocator.free(value.lower_bounds);
        },
        .named_composite => {
            const info = @typeInfo(T.RowType).@"struct";
            inline for (info.field_names, info.field_types) |name, F|
                releaseValue(F, @field(value.value, name), storage);
        },
        else => {},
    }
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
