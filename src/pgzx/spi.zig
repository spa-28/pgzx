const std = @import("std");
const pg = @import("pgzx_pgsys");

const meta = @import("meta.zig");
const mem = @import("mem.zig");
const err = @import("err.zig");
const datum = @import("datum.zig");
const codec = @import("sql/codec.zig");

// Only the active SPI stack is tracked, in its own procedure contexts. No saved
// plans or backend-lifetime handle registry. The serial prevents address reuse
// from making a finished Session (or one of its handles) live again.
var active_frame: ?*SessionFrame = null;
var frame_serial: u64 = 0;

const SessionFrame = struct {
    serial: u64,
    parent: ?*SessionFrame,
    cursors: ?*CursorLink = null,
    error_generation: u64,
    reset: pg.MemoryContextCallback,

    fn onReset(arg: ?*anyopaque) callconv(.c) void {
        const self: *SessionFrame = @ptrCast(@alignCast(arg));
        // After an ERROR, SPI_finish can free the frame before transaction
        // cleanup drops its portals. Disarm those portal-owned callbacks first.
        var cursor = self.cursors;
        while (cursor) |link| : (cursor = link.next) {
            if (link.portal != null) link.reset.arg = null;
        }
        if (active_frame == self) active_frame = self.parent;
    }
};

const CursorLink = struct {
    portal: pg.Portal,
    reset: *pg.MemoryContextCallback,
    next: ?*CursorLink,

    // SQL CLOSE can be followed by DECLARE reusing both name and address.
    // Invalidate this link when the original portal is destroyed, not on lookup.
    fn onPortalReset(arg: ?*anyopaque) callconv(.c) void {
        const self: *CursorLink = @ptrCast(@alignCast(arg orelse return));
        self.portal = null;
    }

    fn close(self: *CursorLink) !void {
        if (self.portal != null) try err.wrap(pg.SPI_cursor_close, .{self.portal});
    }
};

// Successful native recovery restores the command's entry checkpoint for all
// enclosing frames/triggers. Do not enter another command with a pending error,
// including through legacy spi.exec, which does not call Session.frame().
inline fn runCommand(comptime f: anytype, args: anytype) err.ElogIndicator!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    if (active_frame) |frame| {
        if (frame.error_generation != err.errorGeneration()) return error.PGErrorStack;
    }
    return err.wrapCommand(f, args);
}

const Opened = struct {
    status: c_int,
    work: pg.MemoryContext,
};

fn enterSpi(non_atomic: bool) Opened {
    const rc = if (non_atomic) pg.SPI_connect_ext(pg.SPI_OPT_NONATOMIC) else pg.SPI_connect();
    return .{ .status = rc, .work = pg.CurrentMemoryContext };
}

pub const Session = struct {
    destination: pg.MemoryContext,
    work: pg.MemoryContext,
    serial: u64,

    fn frame(self: Session) SPIError!*SessionFrame {
        const current = active_frame orelse return error.SPIClosed;
        if (current.serial != self.serial) return error.SPIWrongSession;
        if (current.error_generation != err.errorGeneration()) return error.PGErrorStack;
        return current;
    }

    pub fn prepare(self: Session, comptime Params: type, statement: [:0]const u8) !Plan(Params) {
        _ = try self.frame();
        var types = try Plan(Params).resolveParameters();
        const old = pg.MemoryContextSwitchTo(self.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        const handle = try runCommand(pg.SPI_prepare_cursor, .{ statement.ptr, @as(c_int, types.len), if (types.len == 0) null else &types, pg.CURSOR_OPT_NO_SCROLL });
        try checkStatus(pg.SPI_result);
        if (handle == null) return error.SPIArgument;
        return .{ .session = self, .handle = handle, .parameter_types = types };
    }

    pub fn query(self: Session, statement: [:0]const u8, options: ExecOptions) SPIError!Rows {
        _ = try self.frame();
        _ = try execImpl(statement, options);
        return Rows.init(self);
    }

    pub fn queryTyped(self: Session, comptime T: type, statement: [:0]const u8, options: ExecOptions) SPIError!RowsOf(T) {
        return (try self.query(statement, options)).typed(T);
    }

    pub fn convProcessed(self: Session, comptime T: type, row: c_int, col: c_int) !T {
        _ = try self.frame();
        if (row < 0) return err.PGError.SPIInvalidRowIndex;
        return convBinValue(T, SPIFrame.get(self), @intCast(row), col);
    }
};

fn open(non_atomic: bool) SPIError!Session {
    const destination = pg.CurrentMemoryContext;
    // err.wrap restores the entry context even on success. Capture work inside it.
    const entered = try err.wrap(enterSpi, .{non_atomic});
    try checkStatus(entered.status);
    if (entered.status != pg.SPI_OK_CONNECT) return error.SPIConnectFailed;
    _ = pg.MemoryContextSwitchTo(entered.work);
    var bound = mem.MemoryContextAllocator.init(entered.work, .{});
    const frame = bound.allocator().create(SessionFrame) catch |cause| {
        _ = pg.MemoryContextSwitchTo(destination);
        _ = try err.wrap(pg.SPI_finish, .{});
        return cause;
    };
    frame_serial += 1;
    frame.* = .{
        .serial = frame_serial,
        .parent = active_frame,
        .error_generation = err.errorGeneration(),
        .reset = .{ .func = SessionFrame.onReset, .arg = frame },
    };
    pg.MemoryContextRegisterResetCallback(entered.work, &frame.reset);
    active_frame = frame;
    return .{ .destination = destination, .work = entered.work, .serial = frame.serial };
}

pub fn connect() SPIError!Session {
    return open(false);
}

pub fn connectNonAtomic() SPIError!Session {
    return open(true);
}

/// Release rows, then cursors, then plans before finishing the session. Normal
/// finish also closes forgotten portals (SPI_finish alone does not). After a
/// backend error, do not resume SPI work: let PostgreSQL abort release portals.
/// Owning handles must not be copied. close() is fallible; use explicit `try`
/// on success. A deferred `close() catch {}` is safe when unwinding errors
/// captured by err.wrap (including other pgzx APIs): close returns PGErrorStack
/// without touching backend resources. Do not ignore that error and resume work.
/// finish only unwinds the native frame; transaction abort releases portals.
/// Raw backend longjmp/errors outside err.wrap cannot provide Zig cleanup.
/// When mixing APIs, match each nested native SPI_connect with native SPI_finish
/// and each managed connect with this finish, in stack order. Do not use managed
/// Session/Plan/Cursor operations while a raw native child frame is active.
/// Legacy native-only SPI_connect followed by this finish remains supported
/// when no managed frame is active; it must not close a raw child above one.
pub fn finish() void {
    if (active_frame) |frame| {
        if (frame.error_generation == err.errorGeneration()) {
            while (frame.cursors) |link| {
                // Match legacy finish's void ABI: unexpected cleanup ERROR is
                // rethrown, never swallowed or replaced by another SPI command.
                link.close() catch {
                    err.pgRethrow();
                    unreachable;
                };
                frame.cursors = link.next;
            }
        }
    }
    // Native finish restores its saved caller before deleting the procedure
    // context. err.wrap would restore that deleted entry context afterwards,
    // notably on the legacy native-only path where no managed frame exists.
    _ = pg.SPI_finish();
}

pub const Args = struct {
    types: []const pg.Oid,
    values: []const pg.NullableDatum,

    pub fn has_nulls(self: *const Args) bool {
        for (self.values) |value| {
            if (value.isnull) {
                return true;
            }
        }
        return false;
    }
};

pub const ExecOptions = struct {
    read_only: bool = false,
    limit: c_long = 0,
    args: ?Args = null,
};

pub const SPIError = err.PGError || std.mem.Allocator.Error || error{
    SPIClosed,
    SPIWrongSession,
    SPIInvalidCount,
    SPINotCursor,
};

pub const PlanOptions = struct {
    read_only: bool = false,
    limit: c_long = 0,
};

/// Session-local, reusable prepared statement. Do not copy owning handles.
/// Bind fields map to $1, $2, ... in declaration order, including tuple fields.
/// Each operation releases its bind context; a portal copies its own parameters.
pub fn Plan(comptime Params: type) type {
    const info = switch (@typeInfo(Params)) {
        .@"struct" => |value| value,
        else => @compileError("SPI parameters must be a tuple or struct"),
    };
    const fields = info.field_names;
    if (fields.len > std.math.maxInt(c_int)) @compileError("too many SPI parameters");
    comptime {
        for (info.field_types, info.field_attrs) |T, attrs| {
            if (attrs.@"comptime") @compileError("SPI parameter fields cannot be comptime");
            const descriptor = codec.describe(T) orelse @compileError("unsupported SPI parameter: " ++ @typeName(T));
            if (descriptor.kind == .void_result) @compileError("void cannot be a SPI parameter");
        }
    }
    return struct {
        session: Session,
        handle: pg.SPIPlanPtr,
        parameter_types: [fields.len]pg.Oid,

        const Self = @This();

        fn resolveParameters() ![fields.len]pg.Oid {
            var types: [fields.len]pg.Oid = undefined;
            inline for (info.field_types, 0..) |T, i| types[i] = try codec.resolve(T);
            return types;
        }
        const Bind = struct {
            values: [fields.len]pg.Datum,
            nulls: [fields.len]u8,

            fn init(params: Params, types: [fields.len]pg.Oid, context: pg.MemoryContext) !@This() {
                var result: @This() = undefined;
                inline for (fields, 0..) |field, i| {
                    const value = try codec.encode(info.field_types[i], @field(params, field), types[i], context);
                    result.values[i] = value.value;
                    result.nulls[i] = if (value.isnull) 'n' else ' ';
                }
                return result;
            }
        };

        fn check(self: *const Self, options: PlanOptions) !void {
            if (self.handle == null) return error.SPIClosed;
            _ = try self.session.frame();
            if (options.limit < 0) return error.SPIInvalidCount;
            // A re-created named type must not silently rebind an old plan,
            // even when its parameter is NULL and has no payload to inspect.
            inline for (info.field_types, 0..) |T, i| {
                if (self.parameter_types[i] != try codec.resolve(T)) return error.SqlTypeMismatch;
            }
        }

        pub fn query(self: *Self, params: Params, options: PlanOptions) !Rows {
            return (try self.execute(params, options)).rows;
        }

        fn execute(self: *Self, params: Params, options: PlanOptions) !struct { rows: Rows, status: c_int } {
            try self.check(options);
            var scratch = try mem.createAllocSetContext("pgzx SPI bind", .{ .parent = self.session.work });
            defer scratch.deinit();
            var bind = try Bind.init(params, self.parameter_types, scratch.context());
            // Never enter SPI with CurrentMemoryContext pointing into bind
            // scratch: err.wrap restores its entry context after the call.
            const old = pg.MemoryContextSwitchTo(self.session.work);
            defer _ = pg.MemoryContextSwitchTo(old);
            const status = try runCommand(pg.SPI_execute_plan, .{ self.handle, if (fields.len == 0) null else &bind.values, if (fields.len == 0) null else &bind.nulls, options.read_only, options.limit });
            try checkStatus(status);
            return .{ .rows = Rows.init(self.session), .status = status };
        }

        pub fn queryTyped(self: *Self, comptime T: type, params: Params, options: PlanOptions) !RowsOf(T) {
            return (try self.query(params, options)).typed(T);
        }

        /// Return the SPI command status (not a row count), as spi.exec does.
        pub fn exec(self: *Self, params: Params, options: PlanOptions) !isize {
            var result = try self.execute(params, options);
            defer result.rows.deinit();
            return @intCast(result.status);
        }

        pub fn cursor(self: *Self, params: Params, options: PlanOptions) !Cursor {
            try self.check(options);
            const is_cursor = try err.wrap(pg.SPI_is_cursor_plan, .{self.handle});
            try checkStatus(pg.SPI_result);
            if (!is_cursor) return error.SPINotCursor;
            var scratch = try mem.createAllocSetContext("pgzx SPI bind", .{ .parent = self.session.work });
            defer scratch.deinit();
            var bind = try Bind.init(params, self.parameter_types, scratch.context());
            var bound = mem.MemoryContextAllocator.init(self.session.work, .{});
            const link = try bound.allocator().create(CursorLink);
            errdefer bound.allocator().destroy(link);
            const old = pg.MemoryContextSwitchTo(self.session.work);
            defer _ = pg.MemoryContextSwitchTo(old);
            const portal = try runCommand(pg.SPI_cursor_open, .{ @as([*c]const u8, null), self.handle, if (fields.len == 0) null else &bind.values, if (fields.len == 0) null else &bind.nulls, options.read_only });
            if (portal == null) {
                try checkStatus(pg.SPI_result);
                return error.SPIArgument;
            }
            const frame = try self.session.frame();
            // The link belongs to SPI, the callback to the portal. Either
            // context can go first; the first reset severs the other side.
            const ctx = portal.*.portalContext;
            const reset: *pg.MemoryContextCallback = @ptrCast(@alignCast(try err.wrap(pg.MemoryContextAlloc, .{ ctx, @sizeOf(pg.MemoryContextCallback) })));
            reset.* = .{ .func = CursorLink.onPortalReset, .arg = link };
            link.* = .{ .portal = portal, .reset = reset, .next = frame.cursors };
            pg.MemoryContextRegisterResetCallback(ctx, reset);
            frame.cursors = link;
            return .{ .session = self.session, .link = link, .remaining = if (options.limit == 0) null else options.limit };
        }

        /// Idempotent on this handle. On PGErrorStack, leave backend resources
        /// to SPI_finish/transaction abort rather than issuing cleanup commands.
        pub fn close(self: *Self) !void {
            if (self.handle == null) return;
            _ = try self.session.frame();
            const handle = self.handle;
            self.handle = null;
            const status = try err.wrap(pg.SPI_freeplan, .{handle});
            try checkStatus(status);
        }
    };
}

/// Unnamed forward-only native portal. Each fetch owns an independent Rows;
/// keep those rows alive if borrowed values must survive fetching another batch.
pub const Cursor = struct {
    session: Session,
    link: ?*CursorLink,
    remaining: ?c_long,

    pub fn fetch(self: *Cursor, count: i64) !Rows {
        const link = self.link orelse return error.SPIClosed;
        _ = try self.session.frame();
        if (count <= 0 or count >= std.math.maxInt(c_long)) return error.SPIInvalidCount;
        if (link.portal == null) return error.SPIClosed;
        const amount: c_long = @intCast(if (self.remaining) |left| @min(left, count) else count);
        if (amount == 0) return .{ .row = -1, .spi_frame = .{ .destination = self.session.destination, .work = self.session.work, .processed = 0, .tuptable = null } };
        const old = pg.MemoryContextSwitchTo(self.session.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        try runCommand(pg.SPI_cursor_fetch, .{ link.portal, true, amount });
        if (self.remaining) |*left| left.* -= @intCast(pg.SPI_processed);
        return Rows.init(self.session);
    }

    pub fn close(self: *Cursor) !void {
        const link = self.link orelse return;
        const frame = try self.session.frame();
        // On ERROR the portal may still exist: leave its link for frame reset.
        try link.close();
        self.link = null;
        var slot = &frame.cursors;
        while (slot.*) |current| {
            if (current == link) {
                slot.* = current.next;
                break;
            }
            slot = &current.next;
        }
        pg.pfree(link);
    }
};

pub fn exec(sql: [:0]const u8, options: ExecOptions) SPIError!isize {
    const ret = try execImpl(sql, options);
    if (pg.SPI_tuptable) |tt| pg.SPI_freetuptable(tt);
    return @intCast(ret);
}

fn execImpl(sql: [:0]const u8, options: ExecOptions) SPIError!c_int {
    if (options.args) |args| {
        if (args.types.len != args.values.len) {
            return err.PGError.SPIArgument;
        }

        var arena = std.heap.ArenaAllocator.init(mem.PGCurrentContextAllocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const n = args.types.len;
        const nulls: [*c]const u8 = blk: {
            if (args.has_nulls()) {
                var buf = try allocator.alloc(u8, n);
                for (args.values, 0..) |value, i| {
                    buf[i] = if (value.isnull) 'n' else ' ';
                }
                break :blk buf.ptr;
            } else {
                break :blk null;
            }
        };

        const values: [*c]pg.Datum = blk: {
            var buf = try allocator.alloc(pg.Datum, n);
            for (args.values, 0..) |arg, i| {
                buf[i] = arg.value;
            }
            break :blk buf.ptr;
        };

        const status = try runCommand(pg.SPI_execute_with_args, .{
            sql.ptr,
            @as(c_int, @intCast(n)),
            @constCast(args.types.ptr),
            values,
            nulls,
            options.read_only,
            options.limit,
        });
        try checkStatus(status);
        return status;
    } else {
        const status = try runCommand(pg.SPI_execute, .{ sql.ptr, options.read_only, options.limit });
        try checkStatus(status);
        return status;
    }
}

inline fn scanProcessedFrame(frame: SPIFrame, row: usize, values: anytype) !void {
    var column: c_int = 1;
    inline for (comptime std.meta.fieldNames(@TypeOf(values))) |name| {
        const value = @field(values, name);
        column = try scanField(@TypeOf(value), frame, value, row, column);
    }
}

fn scanField(
    comptime fieldType: type,
    frame: SPIFrame,
    to: anytype,
    row: usize,
    column: c_int,
) !c_int {
    if (!meta.isPointer(fieldType)) {
        @compileError("scanField requires a pointer");
    }

    const child_type = meta.pointerElemType(fieldType);
    if (comptime @typeInfo(child_type) == .@"struct" and codec.describe(child_type) == null) {
        var struct_column = column;
        inline for (comptime std.meta.fieldNames(child_type)) |name| {
            const child_ptr = &@field(to.*, name);
            struct_column = try scanField(@TypeOf(child_ptr), frame, child_ptr, row, struct_column);
        }
        return struct_column;
    } else {
        const value = try convBinValue(child_type, frame, row, column);
        to.* = value;
        return column + 1;
    }
}

pub fn OwnedSPIFrameRows(comptime R: type) type {
    return struct {
        rows: R,

        const Self = @This();

        pub inline fn init(r: R) Self {
            return .{ .rows = r };
        }

        pub inline fn deinit(self: *Self) void {
            self.rows.deinit();
            finish();
        }

        pub fn next(self: *Self) meta.fnReturnType(@TypeOf(R.next)) {
            return self.rows.next();
        }

        pub fn scan(self: *Self, values: anytype) !void {
            if (comptime !@hasDecl(R, "scan"))
                @compileError("no scan method available");
            return self.rows.scan(values);
        }
    };
}

// Rows iterates over SPI_tuptable from the last executed SPI query.
// When initializing a Rows iterator we capture the current SPI_tuptable from
// the active SPI frame.
//
// Safety:
// =======
//
// The iterator owns the underlying tuple table and releases it in `deinit`,
// which makes it inert. It must be deinitialized before its SPI frame is
// released with `finish`; accessing it after that is undefined behavior.
//
// Due to SPI managing a stack of SPI frames it is safe to use `connect` to
// create a child frame to run queries while iterating over the rows.
//
pub const Rows = struct {
    row: isize,
    spi_frame: SPIFrame,
    scratch: ?mem.MemoryContextAllocator = null,

    fn init(session: Session) Rows {
        return .{
            .row = -1,
            .spi_frame = SPIFrame.get(session),
        };
    }

    fn typed(self: Rows, comptime T: type) RowsOf(T) {
        return RowsOf(T).init(self);
    }

    fn ownedSPIFrame(self: Rows) OwnedSPIFrameRows(Rows) {
        return OwnedSPIFrameRows(Rows).init(self);
    }

    pub fn deinit(self: *Rows) void {
        if (self.scratch) |*scratch| scratch.deinit();
        self.scratch = null;
        if (self.spi_frame.tuptable) |tt| {
            pg.SPI_freetuptable(tt);
        }
        self.spi_frame.tuptable = null;
        self.spi_frame.processed = 0;
        self.row = -1;
    }

    pub fn next(self: *Rows) bool {
        if (self.scratch) |*scratch| scratch.reset();
        const next_idx = self.row + 1;
        if (self.spi_frame.tuptable == null or next_idx >= self.spi_frame.processed) {
            self.row = next_idx;
            return false;
        }
        self.row = next_idx;
        return true;
    }

    pub fn get(self: *Rows, comptime T: type, col: c_int) !T {
        if (self.row < 0) return error.SPIInvalidRowIndex;
        return convBinValue(T, self.spi_frame, @intCast(self.row), col);
    }

    /// View valid until next() (including EOF) or deinit(). Detoast may allocate.
    /// Keep Rows in place; it owns both the tuple table and borrowed scratch.
    pub fn getBorrowed(self: *Rows, comptime T: type, col: c_int) !T {
        if (self.row < 0) return error.SPIInvalidRowIndex;
        const entry = try cell(T, self.spi_frame, @intCast(self.row), col);
        if (self.scratch == null)
            self.scratch = try mem.createAllocSetContext("pgzx SPI borrow", .{ .parent = self.spi_frame.work });
        const target = self.scratch.?.context();
        const old = pg.MemoryContextSwitchTo(target);
        defer _ = pg.MemoryContextSwitchTo(old);
        return codec.decode(T, entry.value, entry.oid, .{ .borrowed = target });
    }

    pub fn scan(self: *Rows, values: anytype) !void {
        if (self.row < 0) {
            return err.PGError.SPIInvalidRowIndex;
        }
        try scanProcessedFrame(self.spi_frame, @intCast(self.row), values);
    }
};

pub fn RowsOf(comptime T: type) type {
    return struct {
        rows: Rows,

        const Self = @This();
        pub const Owned = OwnedSPIFrameRows(Self);

        pub fn init(rows: Rows) Self {
            return .{ .rows = rows };
        }

        pub fn deinit(self: *Self) void {
            self.rows.deinit();
        }

        pub fn ownedSPIFrame(self: Self) Self.Owned {
            return OwnedSPIFrameRows(Self).init(self);
        }

        pub fn next(self: *Self) !?T {
            if (!self.rows.next()) {
                return null;
            }
            var value: T = undefined;
            try self.rows.scan(.{&value});
            return @as(?T, value);
        }
    };
}

// Captured SPI state for a Session's current execution frame.
const SPIFrame = struct {
    destination: pg.MemoryContext,
    work: pg.MemoryContext,
    processed: u64,
    tuptable: ?*pg.SPITupleTable,

    inline fn get(session: Session) SPIFrame {
        return .{
            .destination = session.destination,
            .work = session.work,
            .processed = pg.SPI_processed,
            .tuptable = pg.SPI_tuptable,
        };
    }
};

const Cell = struct {
    value: pg.NullableDatum,
    oid: pg.Oid,
};

fn cell(comptime T: type, frame: SPIFrame, row: usize, col: c_int) !Cell {
    const table = frame.tuptable orelse return error.SPIInvalidRowIndex;
    if (row >= frame.processed) return error.SPIInvalidRowIndex;
    if (col < 1) return error.SPINoAttribute;

    const desc = table.*.tupdesc;
    const oid = try err.wrap(pg.SPI_gettypeid, .{ desc, col });
    try checkStatus(pg.SPI_result);
    if (oid == pg.InvalidOid) return error.SPINoAttribute;
    if (!try codec.accepts(T, oid)) return error.SqlTypeMismatch;
    var nd: pg.NullableDatum = undefined;
    nd.value = try err.wrap(pg.SPI_getbinval, .{ table.*.vals[row], desc, col, &nd.isnull });
    try checkStatus(pg.SPI_result);
    return .{ .value = nd, .oid = oid };
}

fn convBinValue(comptime T: type, frame: SPIFrame, row: usize, col: c_int) !T {
    const entry = try cell(T, frame, row, col);
    return codec.decode(T, entry.value, entry.oid, .{ .copy = frame.destination });
}

fn checkStatus(st: c_int) err.PGError!void {
    switch (st) {
        pg.SPI_ERROR_CONNECT => return err.PGError.SPIConnectFailed,
        pg.SPI_ERROR_ARGUMENT => return err.PGError.SPIArgument,
        pg.SPI_ERROR_COPY => return err.PGError.SPICopy,
        pg.SPI_ERROR_TRANSACTION => return err.PGError.SPITransaction,
        pg.SPI_ERROR_OPUNKNOWN => return err.PGError.SPIOpUnknown,
        pg.SPI_ERROR_UNCONNECTED => return err.PGError.SPIUnconnected,
        pg.SPI_ERROR_NOATTRIBUTE => return err.PGError.SPINoAttribute,
        else => {
            if (st < 0) {
                return err.PGError.SPIError;
            }
        },
    }
}

pub const TestSuite_SPI = struct {
    const TypedRow = struct {
        number: i32,
        flag: bool,
        text: []const u8,
        nullable: ?i32,
    };

    pub fn testTextSurvivesFinish() !void {
        var caller = try mem.createTempAllocSet("sql caller", .{ .parent = pg.CurrentMemoryContext });
        defer caller.deinit();
        var text: []const u8 = undefined;
        {
            const session = try connect();
            defer finish();
            try std.testing.expect(session.work != caller.context());
            try std.testing.expectEqual(session.work, pg.CurrentMemoryContext);
            var rows = try session.query("SELECT 'owned'::text", .{});
            defer rows.deinit();
            try std.testing.expect(rows.next());
            try rows.scan(.{&text});
            try std.testing.expectEqual(caller.context(), pg.GetMemoryChunkContext(@constCast(text.ptr)));
        }
        try std.testing.expectEqual(caller.context(), pg.CurrentMemoryContext);
        try std.testing.expectEqualStrings("owned", text);
    }

    pub fn testBorrowedTextLoop() !void {
        var caller = try mem.createTempAllocSet("sql borrow caller", .{ .parent = pg.CurrentMemoryContext });
        defer caller.deinit();
        const s = try connect();
        defer finish();
        _ = try exec("CREATE TEMP TABLE pgzx_borrow(t text) ON COMMIT DROP", .{});
        _ = try exec("ALTER TABLE pgzx_borrow ALTER COLUMN t SET STORAGE EXTERNAL", .{});
        _ = try exec("INSERT INTO pgzx_borrow SELECT repeat('a',65536) FROM generate_series(1,32)", .{});
        var rows = try s.query("SELECT t FROM pgzx_borrow", .{});
        defer rows.deinit();
        var count: usize = 0;
        var retained: usize = 0;
        var scratch_retained: usize = 0;
        while (rows.next()) {
            const v = try rows.getBorrowed([]const u8, 1);
            try std.testing.expect(rows.scratch.?.allocated(true) >= 65536);
            try std.testing.expectEqual(65536, v.len);
            try std.testing.expectEqual(@as(u8, 'a'), v[65535]);
            count += 1;
            if (count == 1) {
                retained = caller.current.allocated(false);
                scratch_retained = rows.scratch.?.allocated(true);
            } else {
                try std.testing.expect(rows.scratch.?.allocated(true) <= scratch_retained + 2 * 65536);
            }
        }
        try std.testing.expectEqual(32, count);
        try std.testing.expectEqual(retained, caller.current.allocated(false));
        try std.testing.expect(rows.scratch.?.allocated(true) < 65536);

        _ = try exec("INSERT INTO pgzx_borrow VALUES (repeat('b',65536))", .{});
        var pair = try s.query(
            "SELECT a.t, b.t FROM pgzx_borrow a CROSS JOIN pgzx_borrow b " ++
                "WHERE left(a.t,1)='a' AND left(b.t,1)='b' LIMIT 1",
            .{},
        );
        defer pair.deinit();
        try std.testing.expect(pair.next());
        try std.testing.expect(pair.scratch == null);
        const a = blk: {
            const inner = try connect();
            defer finish();
            // First borrowed access must not parent scratch to the nested frame.
            errdefer {
                if (pair.scratch) |*scratch| scratch.deinit();
                pair.scratch = null;
            }
            const value = try pair.getBorrowed([]const u8, 1);
            try std.testing.expectEqual(s.work, pg.MemoryContextGetParent(pair.scratch.?.context()));
            try std.testing.expectEqual(inner.work, pg.CurrentMemoryContext);
            break :blk value;
        };
        const first_field_bytes = pair.scratch.?.allocated(true);
        const b = try pair.getBorrowed([]const u8, 2);
        // Both external values need their detoasted storage until next/deinit.
        try std.testing.expect(pair.scratch.?.allocated(true) >= first_field_bytes + 65536);
        try std.testing.expectEqual(@as(u8, 'a'), a[65535]);
        try std.testing.expectEqual(@as(u8, 'b'), b[65535]);
        {
            const nested = try connect();
            defer finish();
            try std.testing.expectError(error.SqlTypeMismatch, pair.getBorrowed(i32, 1));
            try std.testing.expectEqual(nested.work, pg.CurrentMemoryContext);
            try std.testing.expectEqual(@as(u8, 'a'), a[65535]);
            try std.testing.expectEqual(@as(u8, 'b'), b[65535]);
        }
        var deleted = false;
        var callback = pg.MemoryContextCallback{
            .func = struct {
                fn call(data: ?*anyopaque) callconv(.c) void {
                    const flag: *bool = @ptrCast(@alignCast(data));
                    flag.* = true;
                }
            }.call,
            .arg = &deleted,
        };
        pair.scratch.?.registerResetCallback(&callback);
        pair.deinit();
        try std.testing.expect(deleted);
        try std.testing.expect(pair.scratch == null);
        try std.testing.expectEqual(s.work, pg.CurrentMemoryContext);
        try std.testing.expect(!pair.next());
        try std.testing.expectError(error.SPIInvalidRowIndex, pair.getBorrowed([]const u8, 1));
        rows.deinit();
        try std.testing.expect(rows.scratch == null);
    }

    pub fn testUnconnectedAndArgumentGuards() !void {
        try std.testing.expectError(err.PGError.SPIUnconnected, exec("SELECT 1", .{}));

        const non_null = Args{
            .types = &.{pg.INT4OID},
            .values = &.{.{ .value = 0, .isnull = false }},
        };
        try std.testing.expect(!non_null.has_nulls());

        const with_null = Args{
            .types = &.{pg.INT4OID},
            .values = &.{.{ .value = 0, .isnull = true }},
        };
        try std.testing.expect(with_null.has_nulls());

        const mismatched = Args{
            .types = &.{pg.INT4OID},
            .values = &.{},
        };
        try std.testing.expectError(err.PGError.SPIArgument, exec("SELECT 1", .{ .args = mismatched }));
    }

    pub fn testTypedArguments() !void {
        const session = try connect();
        defer finish();

        const types = [_]pg.Oid{ pg.INT4OID, pg.TEXTOID, pg.INT4OID };
        const values = [_]pg.NullableDatum{
            try datum.toNullableDatum(@as(i32, -42)),
            try datum.toNullableDatumWithOID(@as([]const u8, ""), pg.TEXTOID),
            try datum.toNullableDatum(@as(?i32, null)),
        };
        var rows = try session.queryTyped(TypedRow, "SELECT $1, true, $2, $3", .{
            .args = .{ .types = &types, .values = &values },
        });
        defer rows.deinit();

        const row = (try rows.next()).?;
        try std.testing.expectEqual(@as(i32, -42), row.number);
        try std.testing.expect(row.flag);
        try std.testing.expectEqualStrings("", row.text);
        try std.testing.expectEqual(@as(?i32, null), row.nullable);
        try std.testing.expectEqual(@as(?TypedRow, null), try rows.next());
    }

    pub fn testScanAndProcessedGuards() !void {
        const session = try connect();
        defer finish();

        var rows = try session.query("VALUES (1::int4, 'one'::text), (2::int4, 'two'::text)", .{});
        defer rows.deinit();

        var number: i32 = undefined;
        var text: []const u8 = undefined;
        try std.testing.expectError(err.PGError.SPIInvalidRowIndex, rows.scan(.{ &number, &text }));
        try std.testing.expectError(err.PGError.SPIInvalidRowIndex, session.convProcessed(i32, 2, 1));

        try std.testing.expect(rows.next());
        try rows.scan(.{ &number, &text });
        try std.testing.expectEqual(@as(i32, 1), number);
        try std.testing.expectEqualStrings("one", text);

        try std.testing.expect(rows.next());
        try rows.scan(.{ &number, &text });
        try std.testing.expectEqual(@as(i32, 2), number);
        try std.testing.expectEqualStrings("two", text);
        try std.testing.expect(!rows.next());
        try std.testing.expectError(error.SPIInvalidRowIndex, rows.get(i32, 1));
        try std.testing.expect(!rows.next());
    }

    pub fn testStatusAndLimit() !void {
        const session = try connect();
        defer finish();

        try std.testing.expectEqual(@as(isize, pg.SPI_OK_SELECT), try exec("SELECT 1", .{}));

        var rows = try session.queryTyped(i32, "SELECT generate_series(1, 5)", .{ .limit = 2 });
        defer rows.deinit();

        try std.testing.expectEqual(@as(?i32, 1), try rows.next());
        try std.testing.expectEqual(@as(?i32, 2), try rows.next());
        try std.testing.expectEqual(@as(?i32, null), try rows.next());
    }

    pub fn testProcessedWithoutTupleTable() !void {
        const session = try connect();
        defer finish();

        _ = try exec("CREATE TEMP TABLE pgzx_spi_no_return (value integer) ON COMMIT DROP", .{});
        _ = try exec("INSERT INTO pgzx_spi_no_return VALUES (1)", .{});
        try std.testing.expectEqual(@as(u64, 1), pg.SPI_processed);
        try std.testing.expect(pg.SPI_tuptable == null);
        try std.testing.expectError(err.PGError.SPIInvalidRowIndex, session.convProcessed(i32, 0, 1));
    }

    pub fn testNestedFramesPreserveParentRows() !void {
        const session = try connect();
        defer finish();

        var parent = try session.queryTyped(i32, "VALUES (1::int4), (2::int4)", .{});
        defer parent.deinit();
        try std.testing.expectEqual(@as(?i32, 1), try parent.next());

        {
            const child_session = try connect();
            defer finish();

            var child = try child_session.queryTyped([]const u8, "SELECT 'child'::text", .{});
            defer child.deinit();
            try std.testing.expectEqualStrings("child", (try child.next()).?);
        }

        try std.testing.expectEqual(@as(?i32, 2), try parent.next());
        try std.testing.expectEqual(@as(?i32, null), try parent.next());
    }

    pub fn testNestedTextDestination() !void {
        const caller = pg.CurrentMemoryContext;
        var saved: []const u8 = undefined;
        {
            const outer = try connect();
            defer finish();
            var rows = try outer.query("SELECT 'outer'::text", .{});
            defer rows.deinit();
            try std.testing.expectError(error.SPIInvalidRowIndex, rows.get([]const u8, 1));
            try std.testing.expect(rows.next());
            try std.testing.expectError(error.SPINoAttribute, rows.get(i32, 0));
            try std.testing.expectError(error.SPINoAttribute, rows.get(i32, 2));
            const inner_caller = pg.CurrentMemoryContext;
            {
                const inner = try connect();
                defer finish();
                var child = try inner.queryTyped([]const u8, "SELECT 'inner'::text", .{});
                defer child.deinit();
                const v = (try child.next()).?;
                try std.testing.expectEqual(inner_caller, pg.GetMemoryChunkContext(@constCast(v.ptr)));
                saved = try rows.get([]const u8, 1);
                try std.testing.expectEqual(caller, pg.GetMemoryChunkContext(@constCast(saved.ptr)));
                try std.testing.expectEqual(inner.work, pg.CurrentMemoryContext);
            }
            rows.deinit();
            try std.testing.expect(!rows.next());
            try std.testing.expectError(error.SPIInvalidRowIndex, rows.get([]const u8, 1));
        }
        try std.testing.expectEqualStrings("outer", saved);
    }

    pub fn testOwnedFrameCleanup() !void {
        {
            const session = try connect();
            var rows = (try session.queryTyped(i32, "SELECT 9::int4", .{})).ownedSPIFrame();
            defer rows.deinit();

            try std.testing.expectEqual(@as(?i32, 9), try rows.next());
            try std.testing.expectEqual(@as(?i32, null), try rows.next());
        }

        {
            const session = try connect();
            var rows = (try session.query("SELECT 10::int4", .{})).ownedSPIFrame();
            defer rows.deinit();

            var value: i32 = undefined;
            try std.testing.expect(rows.next());
            try rows.scan(.{&value});
            try std.testing.expectEqual(@as(i32, 10), value);
        }

        try std.testing.expectError(err.PGError.SPIUnconnected, exec("SELECT 1", .{}));
    }
};
