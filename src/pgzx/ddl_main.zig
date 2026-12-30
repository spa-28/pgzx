const std = @import("std");
const options = @import("ddl_options");
const script = @embedFile("generated_sql");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.InvalidArguments;
    if (!std.fs.path.isAbsolute(args[1]) or !std.fs.path.isAbsolute(args[2]) or
        std.fs.path.isAbsolute(args[3])) return error.InvalidSqlPath;
    const io = init.io;
    // Handwritten scripts own their names, even when they happen to match today.
    if (try directory(io, try std.Io.Dir.openDirAbsolute(io, "/", .{}), args[1], false)) |manual| {
        defer manual.close(io);
        _ = manual.statFile(io, options.filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return install(init, args[2], args[3]),
            else => return err,
        };
        return error.ConflictingManualSql;
    }
    try install(init, args[2], args[3]);
}

fn install(init: std.process.Init, prefix: []const u8, path: []const u8) !void {
    const io = init.io;
    // The explicitly selected prefix is trusted, including pglocal's default alias.
    // Descendants are opened/created relative to its handle, without following links.
    const root = try std.Io.Dir.cwd().createDirPathOpen(io, prefix, .{});
    const dest = (try directory(io, root, path, true)).?;
    defer dest.close(io);
    const file = dest.createFile(io, options.filename, .{ .exclusive = true, .truncate = false }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const stat = try dest.statFile(io, options.filename, .{ .follow_symlinks = false });
            if (stat.kind == .sym_link) return error.SymLinkPath;
            if (stat.kind != .file) return error.ConflictingSqlDestination;
            // NONBLOCK also closes the stat/open race against a replacement FIFO.
            const existing: std.Io.File = .{
                .handle = std.posix.openat(dest.handle, options.filename, .{
                    .ACCMODE = .RDONLY,
                    .NONBLOCK = true,
                    .NOFOLLOW = true,
                    .CLOEXEC = true,
                    .NOCTTY = true,
                }, 0) catch |open_err| switch (open_err) {
                    error.SymLinkLoop => return error.SymLinkPath,
                    else => return open_err,
                },
                .flags = .{ .nonblocking = true },
            };
            defer existing.close(io);
            if ((try existing.stat(io)).kind != .file) return error.ConflictingSqlDestination;
            const bytes = try init.arena.allocator().alloc(u8, script.len + 1);
            const len = try existing.readPositionalAll(io, bytes, 0);
            if (!std.mem.eql(u8, script, bytes[0..len])) return error.ConflictingSqlDestination;
            return;
        },
        else => return err,
    };
    defer file.close(io);
    errdefer dest.deleteFile(io, options.filename) catch {};
    try file.writeStreamingAll(io, script);
}

/// Takes ownership of base. Open one descendant at a time without following links.
fn directory(io: std.Io, base: std.Io.Dir, path: []const u8, create: bool) !?std.Io.Dir {
    var dir = base;
    errdefer dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.InvalidSqlPath;
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => next: {
                if (!create) {
                    dir.close(io);
                    return null;
                }
                dir.createDir(io, part, .default_dir) catch |mkdir_err| switch (mkdir_err) {
                    error.PathAlreadyExists => {},
                    else => return mkdir_err,
                };
                break :next try dir.openDir(io, part, .{ .follow_symlinks = false });
            },
            error.NotDir, error.SymLinkLoop => return error.SymLinkPath,
            else => return err,
        };
        dir.close(io);
        dir = next;
    }
    return dir;
}
