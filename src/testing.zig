// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const pgzx = @import("pgzx.zig");
const fmgr_tests = @import("testing/fmgr.zig");
const sql_tests = @import("testing/sql_api.zig");
const guc_tests = @import("testing/guc.zig");
const pg19_shmem = @import("testing/pg19_shmem.zig");
const varatt = @import("pgzx/varatt.zig");

const is_pg19 = pgzx.pg.PG_VERSION_NUM / 10000 == 19;

// Only the unit extension can simulate failure of this specific allocation.
pub var pgzx_test_fail_batch_guard = false;

pub export fn _PG_init() void {
    guc_tests.register();
    @import("testing/public_api.zig").register();
    if (comptime is_pg19) pg19_shmem.register();
}

comptime {
    pgzx.PG_MODULE_MAGIC();
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_mixed", fmgr_tests.mixed);
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_required", fmgr_tests.required);
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_char_round_trip", fmgr_tests.charRoundTrip);
    pgzx.PG_FUNCTION_V1("pgzx_test_fmgr_name_round_trip", fmgr_tests.nameRoundTrip);
    pgzx.PG_FUNCTION_V1("pgzx_sql_raise", sql_tests.raiseViaSpi);
    pgzx.PG_FUNCTION_V1("pgzx_sql_cleaned", sql_tests.wasCleaned);
    if (is_pg19) {
        pgzx.PG_FUNCTION_V1("pgzx_test_shmem_write", pg19_shmem.write);
        pgzx.PG_FUNCTION_V1("pgzx_test_shmem_read", pg19_shmem.read);
    }

    pgzx.testing.registerTests(
        @import("build_options").testfn,
        .{
            pgzx.collections.list.TestSuite_PointerList,
            pgzx.collections.slist.TestSuite_SList,
            pgzx.collections.dlist.TestSuite_DList,
            pgzx.collections.htab.TestSuite_HTab,
            @import("pgzx/lwlock.zig").TestSuite_LWLock,

            pgzx.meta.TestSuite_Meta,
            pgzx.mem.TestSuite_Mem,
            pgzx.node.TestSuite_Node,
            pgzx.datum.TestSuite_Datum,
            sql_tests,
            @import("testing/sql_values.zig"),
            @import("testing/sql_native.zig"),
            @import("testing/sql_named.zig"),
            @import("testing/sql_composite.zig"),
            @import("testing/sql_custom.zig"),
            @import("testing/sql_ddl.zig"),
            @import("testing/sql_arrays.zig"),
            @import("testing/sql_plans.zig"),
            @import("testing/sql_saved_plans.zig"),
            @import("testing/sql_scroll.zig"),
            @import("testing/sql_hold.zig"),
            @import("testing/sql_sets.zig"),
            @import("testing/sql_streams.zig"),
            @import("testing/sql_aggregates.zig"),
            @import("testing/sql_moving.zig"),
            @import("testing/sql_aggregate_state.zig"),
            @import("testing/sql_triggers.zig"),
            @import("testing/sql_transitions.zig"),
            @import("testing/sql_event_triggers.zig"),
            varatt.TestSuite_Varatt,
            pgzx.str.TestSuite_Str,
            pgzx.spi.TestSuite_SPI,
            pgzx.pq.TestSuite_PQ,
            pgzx.err.TestSuite_Err,
            pgzx.elog.TestSuite_Elog,
            @import("testing/public_api.zig"),
            guc_tests.TestSuite_Guc,
        },
    );
}
