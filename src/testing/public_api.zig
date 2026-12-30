//! Instantiate public APIs that are otherwise lazy in the test extension.
const std = @import("std");
const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;
const fdw = pgzx.fdw;

comptime {
    if (pg.PG_VERSION_NUM >= 160000) {
        _ = pg.mbms_is_member;
        _ = pg.check_application_name;
    }
}

const State = extern struct {
    pub const SHMEM_NAME = "pgzx test runtime state";
    value: u32,

    pub fn init() State {
        return .{ .value = 42 };
    }
};

const ZeroState = extern struct {
    pub const SHMEM_NAME = "pgzx test zero state";
    value: u32,
};

var preloaded = false;
var state: *State = undefined;
var zero_state: *ZeroState = undefined;

// A non-inline caller prevents the compiler from folding the slot to &state.
fn registerSlot(slot: **State) void {
    pgzx.shmem.registerSharedState(State, slot);
}

pub fn register() void {
    if (!pg.process_shared_preload_libraries_in_progress) return;
    preloaded = true;
    registerSlot(&state);
    pgzx.shmem.registerSharedState(ZeroState, &zero_state);
}

pub fn testSharedStateStartup() !void {
    if (!preloaded) return error.SkipZigTest;
    try std.testing.expect(pg.ShmemAddrIsValid(state));
    try std.testing.expect(pg.ShmemAddrIsValid(zero_state));
    try std.testing.expectEqual(42, state.value);
    try std.testing.expectEqual(0, zero_state.value);
}

pub fn testSharedStateReregistration() !void {
    if (!preloaded) return error.SkipZigTest;
    // Reinstalling a hook would chain it to itself or displace a later hook.
    const request = pg.shmem_request_hook;
    const startup = pg.shmem_startup_hook;
    registerSlot(&state);
    try std.testing.expectEqual(request, pg.shmem_request_hook);
    try std.testing.expectEqual(startup, pg.shmem_startup_hook);
    var other: *State = undefined;
    try std.testing.expectError(error.PGErrorStack, pgzx.err.wrap(registerSlot, .{&other}));
    pg.FlushErrorState();
}

var flag = pgzx.intr.Signal.new(0);

pub fn testWorkerSignalHandler() !void {
    flag.clear();
    const handler: pg.pqsigfunc = pgzx.bgworker.sigFlagHandler(&flag);
    if (comptime pg.PG_VERSION_NUM >= 190000) handler.?(0, null) else handler.?(0);
    try std.testing.expect(flag.isSet());
}

pub fn testFdwOptionLookup() !void {
    var options = [_]fdw.Option{fdw.Option.OptString("hostname", 1)};
    const list = fdw.OptionList.init(&options);
    const multi = fdw.MultiOptionList.init(&.{list});
    var def = pg.DefElem{ .type = pg.T_DefElem, .defname = @constCast("hostname") };
    try std.testing.expect(multi.findOption(&def, 1) == &options[0]);
    try std.testing.expect(multi.findOption(&def, 2) == null);
    try std.testing.expect(fdw.findAndValidateOption(&options, &def, 1));
    try std.testing.expect(!fdw.findAndValidateOption(&options, &def, 2));
}

pub fn testFdwValidation() !void {
    const list = fdw.OptionList.init(&.{fdw.Option.OptString("hostname", 1)});
    const multi = fdw.MultiOptionList.init(&.{list});
    var def = pg.DefElem{ .type = pg.T_DefElem, .defname = @constCast("hostname") };
    const defs = fdw.DefElemList.init1(&def);
    defer defs.deinit();
    inline for (.{ list, multi }) |validator| {
        def.defname = @constCast("hostname");
        fdw.validateOptions(validator, defs.rawList(), 1);
        def.defname = @constCast("hostnam");
        try std.testing.expectError(error.PGErrorStack, pgzx.err.wrap(fdw.validateOptions, .{ validator, defs.rawList(), @as(pg.Oid, 1) }));
        const report = pg.CopyErrorData();
        pg.FlushErrorState();
        defer pg.FreeErrorData(report);
        try std.testing.expectEqual(pg.ERRCODE_INVALID_PARAMETER_VALUE, report.*.sqlerrcode);
        try std.testing.expectEqualStrings("invalid option \"hostnam\"", std.mem.span(report.*.message));
        if (comptime pg.PG_VERSION_NUM >= 160000) {
            try std.testing.expect(report.*.hint != null);
            try std.testing.expectEqualStrings("did you mean \"hostname\"?", std.mem.span(report.*.hint));
        } else {
            try std.testing.expect(report.*.hint == null);
        }
    }
}
