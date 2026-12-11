const pgzx = @import("../pgzx.zig");
const pg = pgzx.pg;

const Table = pgzx.KVHashTable(u32, i32);
const name = "pgzx test shared hash";
const capacity = 16;
const key: u32 = 42;
var startup_table: ?Table = null;
var reader_table: ?Table = null;

pub fn register() void {
    if (pg.process_shared_preload_libraries_in_progress) pgzx.shmem.registerHooks(@This());
}

pub fn requestHook() void {
    // Reserve space for the legacy ShmemInitHash path, not a pre-created ShmemRequestHash.
    pg.RequestAddinShmemSpace(pg.hash_estimate_size(capacity, @sizeOf(Table.Entry)));
    pg.RequestNamedLWLockTranche(name, 1);
}

pub fn startupHook() void {
    startup_table = openTable() catch |err| {
        if (err == error.PGErrorStack) pgzx.pgRethrow();
        @panic(@errorName(err));
    };
}

fn openTable() !Table {
    return Table.initShmem(name, 1, capacity, .{});
}

pub fn write(value: i32) !void {
    const table = startup_table orelse return error.SharedHashNotPreloaded;
    const lock = &pg.GetNamedLWLockTranche(name)[0].lock;
    _ = pg.LWLockAcquire(lock, pg.LW_EXCLUSIVE);
    defer pg.LWLockRelease(lock);
    try table.put(&key, value);
}

pub fn read() !i32 {
    if (startup_table == null) return error.SharedHashNotPreloaded;
    const lock = &pg.GetNamedLWLockTranche(name)[0].lock;
    _ = pg.LWLockAcquire(lock, pg.LW_SHARED);
    defer pg.LWLockRelease(lock);
    // Attach once per reader backend instead of using the inherited startup handle.
    if (reader_table == null) reader_table = try openTable();
    const entry = reader_table.?.getEntry(&key) orelse return error.SharedHashEntryMissing;
    return entry.ptr.value;
}
