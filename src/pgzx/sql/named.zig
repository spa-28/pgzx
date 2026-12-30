const std = @import("std");
const pg = @import("pgzx_pgsys");
const err = @import("../err.zig");

/// Exact catalog identity; never resolved through search_path. An extension
/// qualifier follows its current namespace and also requires object membership.
pub const Identity = struct {
    schema: ?[]const u8 = null,
    extension: ?[]const u8 = null,
    name: []const u8,

    pub fn validate(comptime self: Identity) void {
        if ((self.schema == null) == (self.extension == null))
            @compileError("pgzx.sql: identity requires exactly one schema or extension qualifier");
        identifier(self.name);
        identifier(self.schema orelse self.extension.?);
    }

    pub fn sameType(a: Identity, b: Identity) bool {
        return std.mem.eql(u8, a.name, b.name) and
            sameQualifier(a.schema, b.schema) and sameQualifier(a.extension, b.extension);
    }
};

fn sameQualifier(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |value| return if (b) |other| std.mem.eql(u8, value, other) else false;
    return b == null;
}

fn identifier(comptime text: []const u8) void {
    if (text.len == 0 or text.len >= pg.NAMEDATALEN or std.mem.findScalar(u8, text, 0) != null)
        @compileError("pgzx.sql: identifier must be nonempty, NUL-free and shorter than NAMEDATALEN");
}

pub fn resolve(comptime id: Identity, category: u8) !pg.Oid {
    comptime id.validate();
    const oid = try err.wrap(pg.pgzx_named_type, .{
        if (id.schema) |schema| (schema ++ "\x00").ptr else null,
        if (id.extension) |extension| (extension ++ "\x00").ptr else null,
        (id.name ++ "\x00").ptr,
        category,
    });
    if (oid == pg.InvalidOid) return error.SqlTypeMismatch;
    return oid;
}

pub fn validateStorage(oid: pg.Oid, length: i16, alignment: u8) !void {
    if (!try err.wrap(pg.pgzx_custom_storage, .{ oid, length, alignment })) return error.SqlTypeMismatch;
}

pub fn arrayType(element: pg.Oid) !pg.Oid {
    const oid = try err.wrap(pg.pgzx_named_array_type, .{element});
    if (oid == pg.InvalidOid) return error.SqlTypeMismatch;
    return oid;
}

/// Zig tag values and declaration order have no SQL meaning. Only labels cross
/// the boundary; a SQL label absent from E is rejected, never coerced by ordinal.
pub fn Enum(comptime id: Identity, comptime E: type) type {
    comptime {
        id.validate();
        if (@typeInfo(E) != .@"enum" or @typeInfo(E).@"enum".mode != .exhaustive)
            @compileError("pgzx.sql: Enum requires an exhaustive Zig enum");
        for (@typeInfo(E).@"enum".field_names) |label| identifier(label);
    }
    return struct {
        value: E,
        pub const identity = id;
        pub const EnumType = E;

        pub fn resolveType() !pg.Oid {
            return resolve(id, pg.TYPTYPE_ENUM);
        }
    };
}

pub fn read(comptime T: type, value: pg.Datum) !T {
    const label = try err.wrap(pg.pgzx_enum_label, .{value});
    defer pg.pfree(label);
    return .{ .value = std.meta.stringToEnum(T.EnumType, std.mem.span(label)) orelse return error.UnknownEnumLabel };
}

pub fn write(value: anytype, oid: pg.Oid) !pg.Datum {
    return err.wrap(pg.pgzx_enum_value, .{ oid, @tagName(value.value).ptr });
}
