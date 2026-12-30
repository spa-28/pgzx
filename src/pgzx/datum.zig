// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");

const pg = @import("pgzx_pgsys");

const err = @import("err.zig");
const mem = @import("mem.zig");
const meta = @import("meta.zig");
const varatt = @import("varatt.zig");

pub fn fromNullableDatum(comptime T: type, d: pg.NullableDatum) !T {
    return findConv(T).fromNullableDatum(d);
}

pub fn fromNullableDatumWithOID(comptime T: type, d: pg.NullableDatum, oid: ?pg.Oid) !T {
    return findConv(T).fromNullableDatumWithOID(d, oid);
}

pub fn fromDatum(comptime T: type, d: pg.Datum, is_null: bool) !T {
    return findConv(T).fromNullableDatum(.{ .value = d, .isnull = is_null });
}

pub fn fromDatumWithOID(comptime T: type, d: pg.Datum, is_null: bool, oid: ?pg.Oid) !T {
    return findConv(T).fromNullableDatumWithOID(.{ .value = d, .isnull = is_null }, oid);
}

pub fn toNullableDatum(v: anytype) !pg.NullableDatum {
    return findConv(@TypeOf(v)).toNullableDatum(v);
}

pub fn toNullableDatumWithOID(v: anytype, oid: ?pg.Oid) !pg.NullableDatum {
    return findConv(@TypeOf(v)).toNullableDatumWithOID(v, oid);
}

// pub fn Conv(comptime T: type, comptime from: anytype, comptime to: anytype) type {
pub fn Conv(comptime context: type) type {
    return struct {
        pub const Type = context.Type;

        const Self = @This();

        pub fn fromNullableDatum(d: pg.NullableDatum) !Type {
            return Self.fromNullableDatumWithOID(d, null);
        }

        pub fn fromNullableDatumWithOID(d: pg.NullableDatum, oid: ?pg.Oid) !Type {
            if (d.isnull) {
                return err.PGError.UnexpectedNullValue;
            }
            return try context.from(d.value, normalizeOid(oid));
        }

        pub fn toNullableDatum(v: Type) !pg.NullableDatum {
            return Self.toNullableDatumWithOID(v, null);
        }

        pub fn toNullableDatumWithOID(v: Type, oid: ?pg.Oid) !pg.NullableDatum {
            return .{
                .value = try context.to(v, normalizeOid(oid)),
                .isnull = false,
            };
        }
    };
}

pub fn ConvNoFail(comptime context: type) type {
    return Conv(struct {
        pub const Type = context.Type;

        pub fn from(d: pg.Datum, oid: pg.Oid) !Type {
            return context.from(d, oid);
        }

        pub fn to(v: Type, oid: pg.Oid) !pg.Datum {
            return context.to(v, oid);
        }
    });
}

pub fn SimpleConv(comptime T: type, comptime from_datum: anytype, comptime to_datum: anytype) type {
    return ConvNoFail(struct {
        pub const Type = T;

        pub fn from(d: pg.Datum, oid: pg.Oid) !Type {
            _ = oid;
            return from_datum(d);
        }

        pub fn to(v: Type, oid: pg.Oid) !pg.Datum {
            _ = oid;
            return to_datum(v);
        }
    });
}

/// Conversion decorator for optional types.
pub fn OptConv(comptime C: anytype) type {
    return struct {
        pub const Type = ?C.Type;

        const Self = @This();

        pub fn fromNullableDatum(d: pg.NullableDatum) !Type {
            return try Self.fromNullableDatumWithOID(d, null);
        }

        pub fn fromNullableDatumWithOID(d: pg.NullableDatum, oid: ?pg.Oid) !Type {
            if (d.isnull) {
                return null;
            }
            return try if (@hasDecl(C, "fromNullableDatumWithOID"))
                C.fromNullableDatumWithOID(d, oid)
            else
                C.fromNullableDatum(d);
        }

        pub fn toNullableDatum(v: Type) !pg.NullableDatum {
            return Self.toNullableDatumWithOID(v, null);
        }

        pub fn toNullableDatumWithOID(v: Type, oid: ?pg.Oid) !pg.NullableDatum {
            if (v) |value| {
                return if (@hasDecl(C, "toNullableDatumWithOID"))
                    C.toNullableDatumWithOID(value, oid)
                else
                    C.toNullableDatum(value);
            } else {
                return .{
                    .value = 0,
                    .isnull = true,
                };
            }
        }
    };
}

/// Map concrete type to their converters.
/// This allows us find to return pre-defined converters besides relying on
/// reflection only.
var directMappings = .{
    .{ pg.Datum, PGDatum },
};

pub fn findConv(comptime T: type) type {
    if (isConv(T)) { // is T already a converter?
        return T;
    }
    comptime for (directMappings) |e| {
        if (e[0] == T) {
            return e[1];
        }
    };

    // TODO:
    // allow types to implement conversion functions directly
    // in that case we will return the original type by wrapping it in
    // Conv

    return switch (@typeInfo(T)) {
        .void => Void,
        .bool => Bool,
        .int => |i| switch (i.signedness) {
            .signed => switch (i.bits) {
                8 => Int8,
                16 => Int16,
                32 => Int32,
                64 => Int64,
                else => @compileError("unsupported int type"),
            },
            .unsigned => switch (i.bits) {
                8 => UInt8,
                16 => UInt16,
                32 => UInt32,
                64 => UInt64,
                else => @compileError("unsupported unsigned int type"),
            },
        },
        .float => |f| switch (f.bits) {
            32 => Float32,
            64 => Float64,
            else => @compileError("unsupported float type"),
        },
        .optional => |opt| OptConv(findConv(opt.child)),
        .array => @compileLog("fixed size arrays not supported"),
        .pointer => blk: {
            if (!meta.isStringLike(T)) {
                @compileLog("type:", T);
                @compileError("unsupported ptr type");
            }
            break :blk if (meta.hasSentinal(T)) SliceU8Z else SliceU8;
        },
        else => {
            @compileLog("type:", T);
            @compileError("type not supported");
        },
    };
}

/// SimpleConv ignores OIDs, and OptConv forwards them only if its child can use them.
pub fn needsOid(comptime T: type, comptime direction: enum { from, to }) bool {
    if (@typeInfo(T) == .optional) return needsOid(@typeInfo(T).optional.child, direction);
    if (T == void or meta.isPrimitive(T)) return false;
    return @hasDecl(findConv(T), if (direction == .from) "fromNullableDatumWithOID" else "toNullableDatumWithOID");
}

inline fn isConv(comptime T: type) bool {
    // we require T to be a struct with the following fields:
    // Type: type
    // fromDatum: fn(d: pg.Datum) !Type
    // toDatum: fn(v: Type) !pg.Datum

    if (@typeInfo(T) != .@"struct") {
        return false;
    }

    // TODO: improve checks
    return @hasDecl(T, "Type") and @hasDecl(T, "fromNullableDatum") and @hasDecl(T, "toNullableDatum");
}

inline fn normalizeOid(oid: ?pg.Oid) pg.Oid {
    return oid orelse pg.InvalidOid;
}

pub const Void = SimpleConv(void, idDatum, toVoid);
pub const Bool = SimpleConv(bool, datumGetBool, boolGetDatum);
pub const Int8 = SimpleConv(i8, datumGetInt8, int8GetDatum);
pub const Int16 = SimpleConv(i16, pg.DatumGetInt16, pg.Int16GetDatum);
pub const Int32 = SimpleConv(i32, pg.DatumGetInt32, pg.Int32GetDatum);
pub const Int64 = SimpleConv(i64, pg.DatumGetInt64, pg.Int64GetDatum);
pub const UInt8 = SimpleConv(u8, pg.DatumGetUInt8, pg.UInt8GetDatum);
pub const UInt16 = SimpleConv(u16, pg.DatumGetUInt16, pg.UInt16GetDatum);
pub const UInt32 = SimpleConv(u32, pg.DatumGetUInt32, pg.UInt32GetDatum);
pub const UInt64 = SimpleConv(u64, pg.DatumGetUInt64, pg.UInt64GetDatum);
pub const Float32 = SimpleConv(f32, pg.DatumGetFloat4, pg.Float4GetDatum);
pub const Float64 = SimpleConv(f64, pg.DatumGetFloat8, pg.Float8GetDatum);
pub const PGDatum = SimpleConv(pg.Datum, idDatum, idDatum);

pub const SliceU8Z = Conv(struct {
    pub const Type = [:0]const u8;
    pub const from = getDatumStringLikeZ;
    pub const to = sliceToDatumStringLikeZ;
});

pub const SliceU8 = Conv(struct {
    pub const Type = []const u8;
    pub const from = getDatumStringLikeZ;
    pub const to = sliceToDatumStringLike;
});

// TODO: conversion decorator for array types

// TODO: conversion decorator for jsonb decoding/encoding types

fn idDatum(d: pg.Datum) pg.Datum {
    return d;
}

fn datumGetBool(d: pg.Datum) bool {
    return d != 0;
}

fn boolGetDatum(value: bool) pg.Datum {
    return @intFromBool(value);
}

fn toVoid(d: void) pg.Datum {
    _ = d;
    return 0;
}

fn datumGetInt8(d: pg.Datum) i8 {
    return @bitCast(@as(u8, @truncate(d)));
}

fn int8GetDatum(value: i8) pg.Datum {
    // Match the old Int8GetDatum's signed conversion, removed in PG19.
    return pg.Int16GetDatum(value);
}

pub fn getDatumStringLike(datum: pg.Datum, oid: pg.Oid) ![]const u8 {
    return getDatumStringLikeZ(datum, oid);
}

/// Convert a datum to a TEXT slice. This function detoast the datum if necessary.
/// All allocations will be performed in the Current Memory Context.
pub fn getDatumTextSlice(datum: pg.Datum, oid: pg.Oid) ![]const u8 {
    return getDatumTextSliceZ(datum, oid);
}

pub inline fn getDatumCString(datum: pg.Datum) ![]const u8 {
    return getDatumCStringZ(datum);
}

pub fn getDatumStringLikeZ(datum: pg.Datum, oid: pg.Oid) ![:0]const u8 {
    return switch (oid) {
        pg.CHAROID => getDatumCharZ(datum),
        pg.NAMEOID => getDatumNameZ(datum),
        pg.CSTRINGOID => getDatumCStringZ(datum),
        else => getDatumTextSliceZ(datum),
    };
}

pub fn getDatumCharZ(datum: pg.Datum) ![:0]const u8 {
    var buffer = try mem.PGCurrentContextAllocator.alloc(u8, 2);
    buffer[0] = pg.DatumGetChar(datum);
    buffer[1] = 0;
    return buffer[0..1 :0];
}

pub fn getDatumNameZ(datum: pg.Datum) ![:0]const u8 {
    const name = pg.DatumGetName(datum);
    const data = name.*.data[0..];
    const len = std.mem.indexOfScalar(u8, data, 0) orelse
        return err.PGError.StringLengthMismatch;
    return data[0..len :0];
}

pub inline fn getDatumCStringZ(datum: pg.Datum) ![:0]const u8 {
    return std.mem.span(pg.DatumGetCString(datum));
}

/// Convert a datum to a TEXT slice. This function detoast the datum if necessary.
/// All allocations will be performed in the Current Memory Context.
///
pub fn getDatumTextSliceZ(datum: pg.Datum) ![:0]const u8 {
    const original: [*c]pg.struct_varlena = @ptrCast(@alignCast(pg.DatumGetPointer(datum)));
    const unpacked = try err.wrap(pg.pg_detoast_datum_packed, .{original});
    defer if (unpacked != original) pg.pfree(unpacked);

    const len = varatt.VARSIZE_ANY_EXHDR(unpacked);
    var buffer = try mem.PGCurrentContextAllocator.alloc(u8, len + 1);
    std.mem.copyForwards(u8, buffer, varatt.VARDATA_ANY(unpacked)[0..len]);
    buffer[len] = 0;
    return buffer[0..len :0];
}

pub fn sliceToDatumStringLikeZ(slice: [:0]const u8, oid: pg.Oid) !pg.Datum {
    return switch (oid) {
        pg.CHAROID => sliceToDatumChar(slice),
        pg.NAMEOID => sliceToDatumName(slice),
        pg.CSTRINGOID => sliceToDatumCStringZ(slice),
        else => sliceToDatumTextZ(slice),
    };
}

pub fn sliceToDatumStringLike(slice: []const u8, oid: pg.Oid) !pg.Datum {
    return switch (oid) {
        pg.CHAROID => sliceToDatumChar(slice),
        pg.NAMEOID => sliceToDatumName(slice),
        pg.CSTRINGOID => sliceToDatumCString(slice),
        else => sliceToDatumText(slice),
    };
}

pub fn sliceToDatumChar(slice: []const u8) !pg.Datum {
    if (slice.len != 1) return err.PGError.StringLengthMismatch;
    // translate-c maps plain C char to u8 even on signed-char targets.
    return if (pg.CHAR_MIN < 0) int8GetDatum(@bitCast(slice[0])) else slice[0];
}

pub fn sliceToDatumName(slice: []const u8) !pg.Datum {
    if (slice.len >= pg.NAMEDATALEN) return err.PGError.StringLengthMismatch;

    const name = try mem.PGCurrentContextAllocator.create(pg.NameData);
    name.* = .{};
    std.mem.copyForwards(u8, name.data[0..slice.len], slice);
    return @intFromPtr(name);
}

pub inline fn sliceToDatumCString(slice: []const u8) !pg.Datum {
    const alloc = mem.PGCurrentContextAllocator;
    const slice_z = try alloc.dupeSentinel(u8, slice, 0);
    return pg.CStringGetDatum(slice_z.ptr);
}

pub inline fn sliceToDatumCStringZ(slice: [:0]const u8) !pg.Datum {
    return pg.CStringGetDatum(slice.ptr);
}

pub inline fn sliceToDatumText(slice: []const u8) !pg.Datum {
    const text = pg.cstring_to_text_with_len(slice.ptr, @intCast(slice.len));
    return @intFromPtr(text);
}

pub inline fn sliceToDatumTextZ(slice: [:0]const u8) !pg.Datum {
    return sliceToDatumText(slice);
}

pub inline fn useStringPointer(oid: pg.Oid) bool {
    return oid == pg.CSTRINGOID;
}

pub const TestSuite_Datum = struct {
    fn expectRoundTrip(value: anytype) !void {
        const nullable = try toNullableDatum(value);
        try std.testing.expect(!nullable.isnull);
        try std.testing.expectEqual(value, try fromNullableDatum(@TypeOf(value), nullable));
    }

    pub fn testPrimitiveRoundTrips() !void {
        try expectRoundTrip(false);
        try expectRoundTrip(true);
        try expectRoundTrip(@as(i8, std.math.minInt(i8)));
        try expectRoundTrip(@as(i8, std.math.maxInt(i8)));
        try expectRoundTrip(@as(i16, std.math.minInt(i16)));
        try expectRoundTrip(@as(i16, std.math.maxInt(i16)));
        try expectRoundTrip(@as(i32, std.math.minInt(i32)));
        try expectRoundTrip(@as(i32, std.math.maxInt(i32)));
        try expectRoundTrip(@as(i64, std.math.minInt(i64)));
        try expectRoundTrip(@as(i64, std.math.maxInt(i64)));
        try expectRoundTrip(@as(u8, std.math.maxInt(u8)));
        try expectRoundTrip(@as(u16, std.math.maxInt(u16)));
        try expectRoundTrip(@as(u32, std.math.maxInt(u32)));
        try expectRoundTrip(@as(u64, std.math.maxInt(u64)));
        try expectRoundTrip(@as(f32, -1.25));
        try expectRoundTrip(@as(f64, 42.5));
    }

    pub fn testOptionalNulls() !void {
        const none: ?i32 = null;
        const nullable = try toNullableDatum(none);
        try std.testing.expect(nullable.isnull);
        try std.testing.expectEqual(@as(pg.Datum, 0), nullable.value);
        try std.testing.expectEqual(@as(?i32, null), try fromNullableDatum(?i32, nullable));
        try std.testing.expectError(err.PGError.UnexpectedNullValue, fromNullableDatum(i32, nullable));

        const some: ?i32 = 42;
        try std.testing.expectEqual(some, try fromNullableDatum(?i32, try toNullableDatum(some)));
    }

    pub fn testStringRoundTrips() !void {
        const literal = "zig";
        const literal_datum = try toNullableDatum(literal);
        try std.testing.expectEqualStrings(literal, try fromNullableDatum([:0]const u8, literal_datum));

        const empty: []const u8 = "";
        const empty_datum = try toNullableDatumWithOID(empty, pg.TEXTOID);
        try std.testing.expectEqualStrings(empty, try fromNullableDatumWithOID([]const u8, empty_datum, pg.TEXTOID));

        const text: [:0]const u8 = "hello";
        const text_datum = try toNullableDatumWithOID(text, pg.TEXTOID);
        try std.testing.expectEqualStrings(text, try fromNullableDatumWithOID([:0]const u8, text_datum, pg.TEXTOID));

        const char: [:0]const u8 = "\xff";
        const native = pg.DirectFunctionCall1Coll(pg.charin, pg.InvalidOid, @intFromPtr(char.ptr));
        const char_datum = try toNullableDatumWithOID(char, pg.CHAROID);
        try std.testing.expectEqual(native, char_datum.value);
        try std.testing.expectEqualStrings(char, try fromNullableDatumWithOID([:0]const u8, char_datum, pg.CHAROID));
        try std.testing.expectError(
            err.PGError.StringLengthMismatch,
            toNullableDatumWithOID(text, pg.CHAROID),
        );

        const name_datum = try toNullableDatumWithOID(text, pg.NAMEOID);
        try std.testing.expectEqualStrings(text, try fromNullableDatumWithOID([:0]const u8, name_datum, pg.NAMEOID));
        const name = pg.DatumGetName(name_datum.value);
        try std.testing.expectEqual(@as(u8, 0), name.*.data[0..][text.len]);

        const cstring_datum = try toNullableDatumWithOID(text, pg.CSTRINGOID);
        try std.testing.expectEqualStrings(text, try fromNullableDatumWithOID([:0]const u8, cstring_datum, pg.CSTRINGOID));
    }

    pub fn testTextConversionCopiesPayload() !void {
        const value = "copied text";
        const text = pg.cstring_to_text_with_len(value.ptr, @intCast(value.len));
        const result = try getDatumTextSliceZ(@intFromPtr(text));

        try std.testing.expectEqualStrings(value, result);
        try std.testing.expectEqual(@as(u8, 0), result.ptr[result.len]);
        try std.testing.expect(@intFromPtr(result.ptr) != @intFromPtr(varatt.VARDATA_ANY(text)));
    }
};
