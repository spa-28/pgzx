// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
//! Support utilities for Postgres memory management.
//!
//! For more details see:
//! - src/backend/utils/mmgr/README

const std = @import("std");

const pg = @import("pgzx_pgsys");
const meta = @import("meta.zig");
const err = @import("err.zig");

/// Allocator for scratch data scoped to the current PostgreSQL memory context.
/// Prefer `MemoryContextAllocator` for containers that may grow while a
/// different context is current.
///
/// The allocation hook returns null on OOM. Alignments above PostgreSQL's
/// `MAXIMUM_ALIGNOF` require PostgreSQL 16.15+, 17.11+, 18.5+, or a final 19.x
/// release, in both the build headers and the running server. Other versions
/// return null rather than asking PostgreSQL for an unsafe no-OOM allocation.
///
/// Remapping grows in the original memory context. If it fails, Zig's `realloc`
/// may fall back to allocating in the current context. For strict context
/// ownership across context switches, use `remap` or a context-bound allocator.
pub const PGCurrentContextAllocator: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = &pgAlloc,
        .free = &pgFree,
        .resize = &pgResize,
        .remap = &pgCurrentRemap,
    },
};

fn pgAlloc(ctx: *anyopaque, len: usize, ptr_align: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    _ = ctx;
    return allocInContext(pg.CurrentMemoryContext, len, ptr_align, pg.MCXT_ALLOC_NO_OOM);
}

fn supportsAlignedNoOOM(version_num: u32, version: []const u8) bool {
    // Numeric versions exclude configure's arbitrary --with-extra-version suffix.
    return switch (version_num / 10000) {
        16 => version_num >= 160015,
        17 => version_num >= 170011,
        18 => version_num >= 180005,
        // PG19 prereleases share 190000 with 19.0; only final releases start with 19.<digit>.
        19 => version.len >= 4 and std.mem.startsWith(u8, version, "19.") and std.ascii.isDigit(version[3]),
        else => false,
    };
}

fn serverSupportsAlignedNoOOM() bool {
    // Read the internal GUCs without allocating or reporting an error. The
    // numeric GUC uses a static buffer; parse it before the next lookup.
    const number = pg.GetConfigOption("server_version_num", true, false);
    if (number == null) return false;
    const version_num = std.fmt.parseUnsigned(u32, std.mem.span(number), 10) catch return false;
    if (version_num / 10000 != 19) return supportsAlignedNoOOM(version_num, "");
    const version = pg.GetConfigOption("server_version", true, false);
    return version != null and supportsAlignedNoOOM(version_num, std.mem.span(version));
}

fn allocInContext(context: pg.MemoryContext, len: usize, ptr_align: std.mem.Alignment, flags: c_int) ?[*]u8 {
    const limit: usize = if (flags & pg.MCXT_ALLOC_HUGE == 0) pg.MaxAllocSize else pg.MaxAllocHugeSize;
    if (len > limit) return null;
    const alignment = ptr_align.toByteUnits();
    if (alignment <= pg.MAXIMUM_ALIGNOF)
        return @ptrCast(pg.MemoryContextAllocExtended(context, len, flags));

    // PG15 lacks an aligned allocation API. PG16+ requires alignment below 128 MiB.
    if (comptime pg.PG_VERSION_NUM < 160000) return null;
    // Aligned allocations add padding. A slab only accepts its exact chunk
    // size and raises ERROR for any other size, even with MCXT_ALLOC_NO_OOM.
    if (context.*.type == pg.T_SlabContext) return null;
    if (alignment >= 128 * 1024 * 1024) return null;

    // Reserve space for PostgreSQL's redirect chunk header and optional debug sentinel.
    const padding = alignment + 2 * @sizeOf(u64) + 1;
    if (len > limit - padding) return null;

    if (flags & pg.MCXT_ALLOC_NO_OOM != 0) {
        if (comptime !supportsAlignedNoOOM(pg.PG_VERSION_NUM, pg.PG_VERSION)) return null;
        // Minor releases can load the same extension binary, so check the server too.
        if (!serverSupportsAlignedNoOOM()) return null;
    }
    return @ptrCast(pg.MemoryContextAllocAligned(context, len, alignment, flags));
}

fn pgFree(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, ret_addr: usize) void {
    _ = ret_addr;
    _ = buf_align;
    _ = ctx;
    pg.pfree(@ptrCast(buf));
}

fn pgResize(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = ret_addr;
    _ = buf_align;
    _ = ctx;

    // allow shrinking only. We set all unused bytes to 0.
    if (new_len < buf.len) {
        @memset(buf[new_len..], 0);
        return true;
    }
    return false;
}

fn pgRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    // Keep in-place shrinks. A bound allocator can let Zig allocate and copy
    // using the same context and flags on growth.
    if (new_len == memory.len or pgResize(ctx, memory, alignment, new_len, ret_addr)) return memory.ptr;
    return null;
}

fn pgCurrentRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    if (pgRemap(ctx, memory, alignment, new_len, ret_addr)) |ptr| return ptr;

    const owner = pg.GetMemoryChunkContext(memory.ptr);
    const ptr = allocInContext(owner, new_len, alignment, pg.MCXT_ALLOC_NO_OOM) orelse return null;
    @memcpy(ptr[0..memory.len], memory);
    pg.pfree(memory.ptr);
    return ptr;
}

pub fn getErrorContext() MemoryContextAllocator {
    return MemoryContextAllocator.init(pg.ErrorContext, .{});
}

/// ErrorContext based memory context allocator.
/// The allocator is configure to use PostgreSQL-throw (longjump) on OOM.
pub fn getErrorContextThrowOOM() MemoryContextAllocator {
    return MemoryContextAllocator.init(pg.ErrorContext, .{ .flags = 0 });
}

pub const AllocSetOptions = struct {
    parent: pg.MemoryContext = null,
    init_size: pg.Size = @intCast(pg.ALLOCSET_DEFAULT_INITSIZE),
    min_size: pg.Size = @intCast(pg.ALLOCSET_DEFAULT_MINSIZE),
    max_size: pg.Size = @intCast(pg.ALLOCSET_DEFAULT_MAXSIZE),

    flags: c_int = MemoryContextAllocator.DEFAULT_FLAGS,
};

/// Create a new AllocSet based memory context.
///
/// If `parent` is null the TopLevel will be used.
pub fn createAllocSetContext(comptime name: [:0]const u8, options: AllocSetOptions) error{PGErrorStack}!MemoryContextAllocator {
    const ctx: pg.MemoryContext = try err.wrap(
        pg.AllocSetContextCreateInternal,
        .{ options.parent, name.ptr, options.min_size, options.init_size, options.max_size },
    );
    return MemoryContextAllocator.init(ctx, .{
        .flags = options.flags,
    });
}

/// Create a temporary AllocSet based memory context and update the CurrentMemoryContext to be
/// the new context.
/// Use `deinit` to restore the previous memory context.
pub fn createTempAllocSet(comptime name: [:0]const u8, options: AllocSetOptions) !TempMemoryContext {
    return TempMemoryContext.init(try createAllocSetContext(name, options));
}

const SlabContextOptions = struct {
    parent: pg.MemoryContext = null,
    block_size: pg.Size = @intCast(pg.SLAB_DEFAULT_BLOCK_SIZE),
    chunk_size: pg.Size,

    flags: c_int = MemoryContextAllocator.DEFAULT_FLAGS,
};

pub fn createSlabContext(comptime name: [:0]const u8, options: SlabContextOptions) !MemoryContextAllocator {
    const ctx: pg.MemoryContext = try err.wrap(
        pg.SlabContextCreate,
        .{ options.parent, name.ptr, options.block_size, options.chunk_size },
    );
    return MemoryContextAllocator.init(ctx, .{
        .flags = options.flags,
    });
}

pub fn createTempSlab(comptime name: [:0]const u8, options: SlabContextOptions) !TempMemoryContext {
    return TempMemoryContext.init(try createSlabContext(name, options));
}

pub fn createGenerationContext(comptime name: [:0]const u8, options: AllocSetOptions) !MemoryContextAllocator {
    const ctx: pg.MemoryContext = try err.wrap(
        pg.GenerationContextCreate,
        .{ options.parent, name.ptr, options.min_size, options.init_size, options.max_size },
    );
    return MemoryContextAllocator.init(ctx, .{
        .flags = options.flags,
    });
}

pub fn createTempGeneration(comptime name: [:0]const u8, options: AllocSetOptions) !TempMemoryContext {
    return TempMemoryContext.init(try createGenerationContext(name, options));
}

pub const TempMemoryContext = struct {
    current: MemoryContextAllocator,
    old: pg.MemoryContext,

    const Self = @This();

    fn init(a: MemoryContextAllocator) Self {
        var self: Self = undefined;
        self.switchTo(a);
        return self;
    }

    pub fn deinit(self: *Self) void {
        _ = pg.MemoryContextSwitchTo(self.old);
        self.current.deinit();
    }

    fn switchTo(self: *Self, ctx: MemoryContextAllocator) void {
        self.current = ctx;
        self.old = pg.MemoryContextSwitchTo(ctx.ctx);
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return self.current.allocator();
    }

    pub fn reset(self: *Self) void {
        self.current.reset();
    }

    pub fn registerResetCallback(self: *Self, cb: *pg.MemoryContextCallback) void {
        self.current.registerResetCallback(cb);
    }

    pub fn registerAllocResetCallbackFn(self: *Self, data: ?*anyopaque, f: pg.MemoryContextCallbackFunction) !void {
        try self.current.registerAllocResetCallbackFn(data, f);
    }

    pub fn registerAllocResetCallback(self: *Self, data: anytype, f: fn (@TypeOf(data)) void) !void {
        try self.current.registerAllocResetCallback(data, f);
    }

    pub fn context(self: *Self) pg.MemoryContext {
        return self.current.ctx;
    }
};

/// Allocator bound to a PostgreSQL memory context. Allocations, including
/// `realloc` growth, use the bound context regardless of `CurrentMemoryContext`.
/// By default it has the same alignment limits as `PGCurrentContextAllocator`.
/// Explicit flags without `MCXT_ALLOC_NO_OOM` (e.g. `.flags = 0`) allow
/// over-alignment on PostgreSQL 16 and later, and let PostgreSQL raise ERROR on OOM.
pub const MemoryContextAllocator = struct {
    // `MemoryContext` already is a pointer type.
    // We only capture the pointer to make sure that all allocation will happen on the chosen memory context.
    ctx: pg.MemoryContext,
    flags: c_int,

    const Self = @This();

    const Options = struct {
        flags: c_int = DEFAULT_FLAGS,
    };

    const DEFAULT_FLAGS: c_int = pg.MCXT_ALLOC_NO_OOM;

    pub fn init(ctx: pg.MemoryContext, opts: Options) Self {
        var self: Self = undefined;
        self.setContext(ctx, opts);
        return self;
    }

    /// Delete the underlying memory context. Only use this function if you
    /// have created a temporary memory context yourself.
    pub fn deinit(self: *Self) void {
        pg.MemoryContextDelete(self.ctx);
        self.ctx = null;
    }

    /// init the allocator with the given context.
    /// The context given MUST NOT be null.
    pub fn setContext(self: *Self, ctx: pg.MemoryContext, opts: Options) void {
        std.debug.assert(ctx != null);
        self.* = .{ .ctx = ctx, .flags = opts.flags };
    }

    pub fn allocated(self: *Self, recurse: bool) usize {
        return pg.MemoryContextMemAllocated(self.ctx, recurse);
    }

    pub fn stats(self: *Self) pg.MemoryContextCounters {
        var counters: pg.MemoryContextCounters = undefined;
        self.ctx.*.methods.*.stats.?(self.ctx, null, null, &counters, false);
        std.log.info("MemoryContextCounters: {}", .{counters});
        return counters;
    }

    pub fn reset(self: *Self) void {
        pg.MemoryContextReset(self.ctx);
    }

    pub fn context(self: *Self) pg.MemoryContext {
        return self.ctx;
    }

    pub fn registerResetCallback(self: *Self, cb: *pg.MemoryContextCallback) void {
        pg.MemoryContextRegisterResetCallback(self.ctx, cb);
    }

    pub fn registerAllocResetCallbackFn(self: *Self, data: ?*anyopaque, f: pg.MemoryContextCallbackFunction) !void {
        const cb = try self.allocator().create(pg.MemoryContextCallback);
        cb.* = .{ .func = f, .arg = data };
        self.registerResetCallback(cb);
    }

    pub fn registerAllocResetCallback(self: *Self, data: anytype, f: fn (@TypeOf(data)) void) !void {
        if (!meta.isPointer(@TypeOf(data)) and !meta.isCPointer(@TypeOf(data))) {
            @compileError("data must be a pointer");
        }
        try self.registerAllocResetCallbackFn(@ptrCast(data), struct {
            fn wrapper(data_ptr: ?*anyopaque) callconv(.c) void {
                f(@ptrCast(@alignCast(data_ptr)));
            }
        }.wrapper);
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &Self.vtable,
        };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = context_alloc,
        .free = pgFree, // pg_free ignores the pointer.
        .resize = pgResize, // pg_resize ignores the pointer.
        .remap = pgRemap, // pg_remap ignores the pointer.
    };

    fn context_alloc(ctx: *anyopaque, len: usize, ptr_align: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *MemoryContextAllocator = @ptrCast(@alignCast(ctx));
        return allocInContext(self.ctx, len, ptr_align, self.flags);
    }
};

pub const TestSuite_Mem = struct {
    pub fn testCurrentContextAllocator() !void {
        const allocator = PGCurrentContextAllocator;
        const owner = pg.CurrentMemoryContext;
        var temporary = try createAllocSetContext("test_realloc_current", .{ .parent = owner });
        defer temporary.deinit();
        var buf = try allocator.alloc(u8, 10);
        defer allocator.free(buf);
        @memset(buf, 42);

        _ = pg.MemoryContextSwitchTo(temporary.context());
        defer _ = pg.MemoryContextSwitchTo(owner);
        buf = try allocator.realloc(buf, 20);
        try std.testing.expectEqual(owner, pg.GetMemoryChunkContext(buf.ptr));
        try std.testing.expectEqual(20, buf.len);
        try std.testing.expect(std.mem.allEqual(u8, buf[0..10], 42));
    }

    pub fn testCurrentRemapRejectsOversizedGrowth() !void {
        const allocator = PGCurrentContextAllocator;
        const owner = pg.CurrentMemoryContext;
        var scratch = try createAllocSetContext("test_remap_scratch", .{ .parent = owner });
        defer scratch.deinit();
        var buf = try allocator.dupe(u8, "original");
        defer allocator.free(buf);

        const previous = pg.MemoryContextSwitchTo(scratch.context());
        defer _ = pg.MemoryContextSwitchTo(previous);
        // The size is invalid without needing to exhaust memory.
        if (allocator.remap(buf, pg.MaxAllocSize + 1)) |grown| {
            // Don't touch the full range if a regression accepts the oversized request.
            buf = &.{};
            pg.pfree(grown.ptr);
            return error.UnexpectedRemap;
        }
        try std.testing.expectEqual(owner, pg.GetMemoryChunkContext(buf.ptr));
        try std.testing.expectEqualStrings("original", buf);
    }

    pub fn testAllocatorAlignment() !void {
        const versions = [_]struct { u32, []const u8, bool }{
            .{ 150019, "15.19", false },
            .{ 160014, "16.14", false },
            .{ 160015, "16.15", true },
            .{ 170010, "17.10", false },
            .{ 170011, "17.11", true },
            .{ 180000, "18.0", false },
            .{ 180004, "18.4", false },
            .{ 180004, "18.42", false }, // A suffix may begin with a digit.
            .{ 180005, "18.5", true },
            .{ 180006, "18.6-local", true },
            .{ 190000, "19beta2", false },
            .{ 190000, "19rc1", false },
            .{ 190000, "19devel", false },
            .{ 190000, "19.0", true },
            .{ 190000, "19.0-local", true },
            .{ 190000, "19.0 (Debian package)", true },
            .{ 190001, "19.1", true },
        };
        for (versions) |version| {
            try std.testing.expectEqual(version[2], supportsAlignedNoOOM(version[0], version[1]));
        }

        var memctx = try createAllocSetContext("testAllocatorAlignment", .{ .flags = pg.MCXT_ALLOC_NO_OOM | pg.MCXT_ALLOC_ZERO });
        defer memctx.deinit();
        var throwing = MemoryContextAllocator.init(memctx.context(), .{ .flags = 0 });

        const alignment = comptime std.mem.Alignment.fromByteUnits(256);
        const aligned_no_oom = supportsAlignedNoOOM(pg.PG_VERSION_NUM, pg.PG_VERSION) and serverSupportsAlignedNoOOM();
        const cases = .{
            .{ PGCurrentContextAllocator, aligned_no_oom, false },
            .{ memctx.allocator(), aligned_no_oom, true },
            .{ throwing.allocator(), pg.PG_VERSION_NUM >= 160000, false },
        };
        inline for (cases) |case| {
            const allocator, const supported, const zeroed = case;
            try std.testing.expectEqual(null, allocator.rawAlloc(pg.MaxAllocHugeSize + 1, alignment, 0));
            if (!supported) {
                try std.testing.expectError(error.OutOfMemory, allocator.alignedAlloc(u8, alignment, 33));
            } else {
                const ptr = allocator.rawAlloc(33, alignment, 0) orelse return error.OutOfMemory;
                defer pg.pfree(ptr); // The pointer must be compatible with native PostgreSQL free.
                try std.testing.expect(alignment.check(@intFromPtr(ptr)));
                if (zeroed) try std.testing.expect(std.mem.allEqual(u8, ptr[0..33], 0));

                var buf = try allocator.alignedAlloc(u8, alignment, 33);
                defer allocator.free(buf);
                @memset(buf, 42);
                const old = buf.ptr;
                buf = try allocator.realloc(buf, 19);
                try std.testing.expectEqual(old, buf.ptr);
                buf = try allocator.realloc(buf, 67);
                try std.testing.expectEqual(67, buf.len);
                try std.testing.expect(alignment.check(@intFromPtr(buf.ptr)));
                try std.testing.expect(std.mem.allEqual(u8, buf[0..19], 42));
                if (zeroed) try std.testing.expect(std.mem.allEqual(u8, buf[19..], 0));
            }
        }
    }

    pub fn testAPI_GetErrorContext() !void {
        // Just test that we can get the error context.
        var allocator = getErrorContext();
        allocator = getErrorContextThrowOOM();
    }

    pub fn testAPI_createAllocSetContext() !void {
        var memctx = try createAllocSetContext("testAllocSetContext", .{});
        memctx.deinit();
    }

    pub fn testAPI_createTempAllocSet() !void {
        const old_current = pg.CurrentMemoryContext;

        var temp = try createTempAllocSet("testTempAllocSet", .{});
        errdefer temp.deinit();

        try std.testing.expect(pg.CurrentMemoryContext == temp.context());

        temp.deinit();
        try std.testing.expect(pg.CurrentMemoryContext == old_current);
    }

    pub fn testSlabRejectsOverAlignment() !void {
        var slab = try createTempSlab("testSlabContext", .{ .parent = pg.CurrentMemoryContext, .chunk_size = 32 });
        defer slab.deinit();

        const alignment = comptime std.mem.Alignment.fromByteUnits(2 * pg.MAXIMUM_ALIGNOF);
        for ([_]std.mem.Allocator{ slab.allocator(), PGCurrentContextAllocator }) |allocator| {
            try std.testing.expectError(error.OutOfMemory, allocator.alignedAlloc(u8, alignment, 32));
            const buf = try allocator.alloc(u8, 32);
            defer allocator.free(buf);
            try std.testing.expectEqual(slab.context(), pg.GetMemoryChunkContext(buf.ptr));
        }
    }

    pub fn testAPI_createTempSlabContext() !void {
        const old_current = pg.CurrentMemoryContext;

        var temp = try createTempSlab("testTempSlab", .{
            .chunk_size = 16,
        });
        errdefer temp.deinit();

        try std.testing.expect(pg.CurrentMemoryContext == temp.context());

        temp.deinit();
        try std.testing.expect(pg.CurrentMemoryContext == old_current);
    }

    pub fn testAPI_createGenerationContext() !void {
        var memctx = try createGenerationContext("testGenerationContext", .{});
        memctx.deinit();
    }

    pub fn testAPI_createTempGenerationContext() !void {
        const old_current = pg.CurrentMemoryContext;

        var temp = try createTempGeneration("testTempGeneration", .{});
        errdefer temp.deinit();

        try std.testing.expect(pg.CurrentMemoryContext == temp.context());

        temp.deinit();
        try std.testing.expect(pg.CurrentMemoryContext == old_current);
    }

    pub fn testMemoryContext_allocator() !void {
        var memctx = try createAllocSetContext("testAllocator", .{ .parent = pg.CurrentMemoryContext });
        defer memctx.deinit();
        var scratch = try createAllocSetContext("testAllocatorScratch", .{ .parent = memctx.context() });
        defer scratch.deinit();

        const allocator = memctx.allocator();
        var buf = try allocator.alloc(u8, 10);
        defer allocator.free(buf);
        @memset(buf, 42);
        try std.testing.expectEqual(memctx.context(), pg.GetMemoryChunkContext(buf.ptr));

        const previous = pg.MemoryContextSwitchTo(scratch.context());
        defer _ = pg.MemoryContextSwitchTo(previous);
        buf = try allocator.realloc(buf, 20);
        try std.testing.expectEqual(20, buf.len);
        try std.testing.expectEqual(memctx.context(), pg.GetMemoryChunkContext(buf.ptr));
        try std.testing.expect(std.mem.allEqual(u8, buf[0..10], 42));
    }

    pub fn testMemoryContext_reset() !void {
        var memctx = try createAllocSetContext("testReset", .{});
        defer memctx.deinit();
        const freespace_init = memctx.stats().freespace;

        var cb_count: usize = 0;
        try memctx.registerAllocResetCallback(&cb_count, struct {
            fn cb(cb_count_ptr: *usize) void {
                cb_count_ptr.* += 1;
            }
        }.cb);

        const buf = try memctx.allocator().alloc(u8, 10);
        _ = buf;
        try std.testing.expect(freespace_init > memctx.stats().freespace);

        memctx.reset();
        try std.testing.expectEqual(freespace_init, memctx.stats().freespace);
        try std.testing.expectEqual(1, cb_count);
    }
};
