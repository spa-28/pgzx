// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
//! PostgreSQL system LWLocks. Never use a fixed MainLWLockArray index across versions.
const std = @import("std");
const pg = @import("pgzx_pgsys");

pub const System = @import("gen_node_tags").LWLocks;

pub const TestSuite_LWLock = struct {
    pub fn testSystemLWLocks() !void {
        // Sample both sides of changes to the lock list across PG15–19.
        inline for (.{
            "AddinShmemInit",  "ShmemIndex",    "XactSLRU",      "OldSnapshotTimeMap",
            "WaitEventCustom", "WALSummarizer", "SerialControl", "AioWorkerSubmissionQueue",
            "WaitLSN",
        }) |name| {
            try std.testing.expectEqual(@hasDecl(pg, name ++ "Lock"), @hasDecl(System, name));
        }
        inline for (comptime std.meta.declarations(System)) |name| {
            const native = if (comptime std.mem.eql(u8, name, "WaitEventExtension")) "WaitEventCustomLock" else name ++ "Lock";
            const lock: *const fn () *pg.LWLock = &@field(System, name);
            try std.testing.expectEqual(@field(pg, native)(), lock());
        }
    }
};
