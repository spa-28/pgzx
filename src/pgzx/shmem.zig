// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");

const pg = @import("pgzx_pgsys");

pub inline fn registerHooks(comptime T: anytype) void {
    if (std.meta.hasFn(T, "requestHook")) {
        registerRequestHook(T.requestHook);
    }
    if (std.meta.hasFn(T, "startupHook")) {
        registerStartupHook(T.startupHook);
    }
}

/// Register one slot per state type during shared preload. The slot itself
/// must outlive the startup hook (normally it is a module-level variable).
pub fn registerSharedState(comptime T: type, shared_state: **T) void {
    const Hooks = struct {
        // PostgreSQL calls startup later, without a user-data argument.
        var slot: ?**T = null;

        pub fn requestHook() void {
            if (std.meta.hasFn(T, "shmemRequest")) {
                T.shmemRequest();
            } else {
                requestSpaceFor(T);
            }
        }

        pub fn startupHook() void {
            var found = false;
            const ptr = pg.ShmemInitStruct(T.SHMEM_NAME, @sizeOf(T), &found);
            const state: *T = @ptrCast(@alignCast(ptr));
            slot.?.* = state;
            if (!found) state.* = if (std.meta.hasFn(T, "init")) T.init() else std.mem.zeroes(T);
        }
    };
    if (Hooks.slot) |slot| {
        if (slot != shared_state)
            @import("elog.zig").ErrorThrow(@src(), "shared state {s} already has a registered slot", .{T.SHMEM_NAME});
        return;
    }
    Hooks.slot = shared_state;
    registerHooks(Hooks);
}

pub inline fn registerRequestHook(f: anytype) void {
    registerHook(f, &pg.shmem_request_hook);
}

pub inline fn registerStartupHook(f: anytype) void {
    registerHook(f, &pg.shmem_startup_hook);
}

inline fn registerHook(f: anytype, hook: anytype) void {
    const ctx = struct {
        var prev_hook: @TypeOf(hook.*) = undefined;
        fn hook_fn() callconv(.c) void {
            if (prev_hook) |prev| {
                prev();
            }
            f();
        }
    };

    ctx.prev_hook = hook.*;
    hook.* = ctx.hook_fn;
}

pub inline fn requestSpaceFor(comptime T: type) void {
    pg.RequestAddinShmemSpace(@sizeOf(T));
}

pub inline fn createAndZero(comptime T: type) *T {
    var found = false;
    const ptr = pg.ShmemInitStruct(T.SHMEM_NAME, @sizeOf(T), &found);
    const shared_state: *T = @ptrCast(@alignCast(ptr));
    if (!found) {
        shared_state.* = std.mem.zeroes(T);
    }
    return shared_state;
}

pub inline fn createAndInit(comptime T: type) *T {
    // TODO: check that T implements init

    var found = false;
    const ptr = pg.ShmemInitStruct(T.SHMEM_NAME, @sizeOf(T), &found);
    const shared_state: *T = @ptrCast(@alignCast(ptr));
    if (!found) {
        shared_state.init();
    }
    return shared_state;
}
