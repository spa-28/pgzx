// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");

pub const pg = @import("pgzx_pgsys");

pub const err = @import("err.zig");
pub const elog = @import("elog.zig");
pub const fmgr = @import("fmgr.zig");
pub const mem = @import("mem.zig");
pub const pgzx_err = @import("err.zig");

/// This function registers a set of test suites to be run inside the Postgres server. A `run_tests` function is
/// registered as a Postgres function that will run all the tests registered. This function is available over
/// SQL (`SELECT run_tests();`). Tests returning `error.SkipZigTest` are reported as skipped and aren't counted as successes.
///
/// You would typically call this function like this:
///
/// ```
/// comptime {
///    pgzx.testing.registerTests(@import("build_options").testfn, .{Tests});
///}
/// ```
///
/// The `build_options.testfn` options should be defined via `build.zig`. It is used to exclude the test function
/// from the production build.
///
/// If your extension has multiple modules, you can call `registerTests` like this to register the test suites
/// from all of them:
///
/// ```
/// comptime {
///    pgzx.testing.registerTests(@import("build_options").testfn), .{
///         @import("module1.zig").Tests,
///         @import("module2.zig").Tests,
///         @import("module2.zig").Tests,
///    });
/// }
/// ```
///
/// Note that you can only call this function once in the extension.
pub inline fn registerTests(comptime testfn: bool, comptime testsuites: anytype) void {
    const T = @TypeOf(testsuites);
    if (@typeInfo(T) != .@"struct") {
        @compileError("registerTests: testsuites must be an array of test suites. Found '" ++ @typeName(T) ++ "'");
    }

    if (testfn) {
        fmgr.PG_FUNCTION_V1("run_tests", runTests(testsuites).run_tests);
    }
}

fn runTests(comptime testsuites: anytype) type {
    return struct {
        fn run_tests() !u32 {
            var success_count: u32 = 0;

            elog.Info(@src(), "Running tests\n", .{});

            inline for (testsuites) |T| {
                success_count += try runTestSuite(T);
            }

            elog.Info(@src(), "Passed {d} test(s)\n", .{success_count});
            return success_count;
        }
    };
}

fn runTestSuite(T: anytype) !u32 {
    var success_count: u32 = 0;

    elog.Info(@src(), "Running test suite: {s}\n", .{@typeName(T)});

    inline for (comptime std.meta.declarations(T)) |name| {
        if (comptime std.mem.startsWith(u8, name, "test")) {
            elog.Info(@src(), "Running test: {s}\n", .{name});

            if (runTestSuiteTest(@field(T, name))) {
                success_count += 1;
            } else |e| switch (@as(anyerror, e)) {
                error.SkipZigTest => elog.Info(@src(), "SKIP: {s}\n", .{name}),
                else => {
                    elog.Info(@src(), "FAIL: {s}\n", .{name});
                    return e;
                },
            }
        }
    }

    return success_count;
}

fn runTestSuiteTest(fun: anytype) !void {
    // create a memory context for the test
    var test_memctx = try mem.createTempAllocSet("test_memory_context", .{ .parent = pg.CurrentMemoryContext });
    defer test_memctx.deinit();

    // capture PG errors in case some test does throw a PG error that we don't want to leak:
    var errctx = pgzx_err.Context.init();
    defer errctx.deinit();
    if (errctx.pg_try()) {
        try fun();
    } else {
        return elog.Error(@src(), "Test failed with Postgres error report: {}\n", .{errctx.errorValue()});
    }
}
