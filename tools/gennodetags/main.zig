// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");

const pg = @import("pgzx_pgsys");

const tagsOnly = std.StaticStringMap(void).initComptime([_]struct { []const u8 }{
    // Internal markers
    .{"T_Invalid"},

    // Tags for internal types
    .{"T_AllocSetContext"},
    .{"T_GenerationContext"},
    .{"T_SlabContext"},
    .{"T_WindowObjectData"},
    .{"T_BumpContext"},

    // PG15 ABI-only tag; the corresponding struct was removed before release.
    .{"T_PathKeyInfo"},

    // List types (only tags, all use the `List` type)
    .{"T_IntList"},
    .{"T_OidList"},
    .{"T_XidList"},
});

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2)
        fatal("wrong number of arguments", .{});

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(arena);

    try buf.appendSlice(arena,
        \\pub const std = @import("std");
        \\
        \\pub const pg = @import("pgzx_pgsys");
        \\
        \\
    );

    // 1. collect all node tags into `node_tags` list using comptime reflection.
    @setEvalBranchQuota(500_000);
    const names = comptime std.meta.declarations(pg);

    // 2. Create `Tag enum` with all known node tags.
    try buf.appendSlice(arena, "pub const Tag = enum (pg.NodeTag) {\n");
    inline for (names) |tag| {
        if (comptime std.mem.startsWith(u8, tag, "T_"))
            try buf.print(arena, "{s} = pg.{s},\n", .{ tag[2..], tag });
    }
    try buf.appendSlice(arena, "};\n\n");

    // 3. Create types -> tags mappings. Only add tags for valid types.
    try buf.appendSlice(arena, "pub const TypeTagTable = .{\n");
    inline for (names) |tag| {
        if (comptime std.mem.startsWith(u8, tag, "T_") and
            !tagsOnly.has(tag) and @hasDecl(pg, tag[2..]))
        {
            try buf.print(arena, ".{{pg.{s}, pg.{s}}},\n", .{ tag, tag[2..] });
        }
    }
    try buf.appendSlice(arena, "};\n");

    try buf.appendSlice(arena,
        \\pub inline fn findTag(comptime T: type) ?Tag {
        \\    inline for (TypeTagTable) |entry| {
        \\        if (entry[1] == T) {
        \\            return @fromBackingInt(entry[0]);
        \\        }
        \\    }
        \\    return null;
        \\}
        \\
        \\pub inline fn findType(comptime tag: Tag) ?type {
        \\    const tag_int: c_int = @intCast(@backingInt(tag));
        \\    inline for (TypeTagTable) |entry| {
        \\        if (entry[0] == tag_int) {
        \\            return entry[1];
        \\        }
        \\    }
        \\    return null;
        \\}
        \\
    );

    // translate-c turns the server's named LWLock macros into inline functions.
    // Keep ordinary, addressable pgzx accessors without embedding slot numbers.
    try buf.appendSlice(arena, "pub const LWLocks = struct {\n");
    inline for (names) |name| {
        if (comptime std.mem.endsWith(u8, name, "Lock") and
            @TypeOf(@field(pg, name)) == @TypeOf(pg.AddinShmemInitLock))
        {
            try buf.print(arena, "pub fn {s}() *pg.LWLock {{ return pg.{s}(); }}\n", .{ name[0 .. name.len - 4], name });
        }
    }
    if (@hasDecl(pg, "WaitEventCustomLock") and !@hasDecl(pg, "WaitEventExtensionLock"))
        try buf.appendSlice(arena, "pub const WaitEventExtension = WaitEventCustom;\n");
    try buf.appendSlice(arena, "};\n");

    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = args[1],
        .data = buf.items,
    });

    return std.process.cleanExit(init.io);
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}
