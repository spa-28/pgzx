// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");
const pg = @import("pgzx_pgsys");

const meta = @import("meta.zig");
const mem = @import("mem.zig");
const err = @import("err.zig");
const datum = @import("datum.zig");
const codec = @import("sql/codec.zig");

// Only live owners are retained. Serials, rather than recycled native addresses,
// identify both frames and plans; closing a plan releases its bookkeeping too.
var active_frame: ?*SessionFrame = null;
var executing_frame: ?*SessionFrame = null;
var frame_serial: u64 = 0;
var plan_serial: u64 = 0;
var saved_plans: PlanIndex = .empty;

const PlanEntry = struct {
    handle: pg.SPIPlanPtr,
    busy: bool = false,
};

// Swap-removal keeps lookup/close expected O(1), without historical tombstones.
const PlanIndex = std.array_hash_map.Auto(u64, PlanEntry);

fn removePlan(owners: *PlanIndex, serial: u64) ?PlanEntry {
    const removed = owners.fetchSwapRemove(serial);
    if (owners == &saved_plans and owners.count() == 0) {
        var bound = mem.MemoryContextAllocator.init(pg.TopMemoryContext, .{});
        owners.deinit(bound.allocator());
        owners.* = .empty;
    }
    return if (removed) |entry| entry.value else null;
}

fn findFrame(serial: u64) ?*SessionFrame {
    var current = active_frame;
    while (current) |frame| : (current = frame.parent) {
        if (frame.serial == serial) return frame;
    }
    return null;
}

fn reservePlan(owners: *PlanIndex, context: pg.MemoryContext) !u64 {
    plan_serial += 1;
    const serial = plan_serial;
    // Also release a partially grown, empty backend index on allocation failure.
    errdefer _ = removePlan(owners, serial);
    var bound = mem.MemoryContextAllocator.init(context, .{});
    try owners.ensureUnusedCapacity(bound.allocator(), 1);
    // Claim the slot before native code: reentrant calls can grow or empty the
    // rest of the index. Retain only the serial, never a relocatable entry pointer.
    owners.putAssumeCapacityNoClobber(serial, .{ .handle = null, .busy = true });
    return serial;
}

fn freePlan(handle: pg.SPIPlanPtr) !void {
    // Native resource cleanup, not a SQL command: safe without SPI_connect and
    // while an original PostgreSQL error is pending. Do not clear its checkpoint.
    const status = try err.wrap(pg.SPI_freeplan, .{handle});
    try checkStatus(status);
    if (status != 0) return error.SPIError;
}

const SessionFrame = struct {
    serial: u64,
    parent: ?*SessionFrame,
    cursors: ?*CursorLink = null,
    plans: PlanIndex = .empty,
    transition: bool = false,
    finishing: bool = false,
    error_generation: u64,
    reset: pg.MemoryContextCallback,

    fn checkReady(self: *const SessionFrame) error{ PGErrorStack, SPIPlanBusy }!void {
        if (self.error_generation != err.errorGeneration()) return error.PGErrorStack;
        if (self.finishing) return error.SPIPlanBusy;
    }

    fn onReset(arg: ?*anyopaque) callconv(.c) void {
        const self: *SessionFrame = @ptrCast(@alignCast(arg));
        // After an ERROR, SPI_finish can free the frame before transaction
        // cleanup drops its portals. Disarm those portal-owned callbacks first.
        var cursor = self.cursors;
        while (cursor) |link| : (cursor = link.next) {
            if (link.portal != null) link.reset.arg = null;
        }
        // A non-atomic parent lives under PortalContext and can be reset
        // before an atomic child under TopTransactionContext during abort.
        var slot = &active_frame;
        while (slot.*) |frame| : (slot = &frame.parent) {
            if (frame == self) {
                slot.* = self.parent;
                break;
            }
        }
    }
};

// SQL CLOSE clears queryDesc before executor finish hooks, while the portal
// still looks READY. Unfetched RETURNING, CTE and utility portals can normally
// lack both an executor and a store, so only apply this check to SELECT.
fn cleaningSelect(portal: pg.Portal) bool {
    return portal.*.strategy == pg.PORTAL_ONE_SELECT and portal.*.status == pg.PORTAL_READY and
        portal.*.queryDesc == null and portal.*.holdStore == null;
}

fn checkPortalBusy(portal: pg.Portal) error{SPIPlanBusy}!void {
    if (portal.*.status == pg.PORTAL_ACTIVE or cleaningSelect(portal)) return error.SPIPlanBusy;
}

// commands/portalcmds.h
extern fn PortalCleanup(portal: pg.Portal) void;

fn guardClose(portal: pg.Portal) void {
    if (portal.*.strategy == pg.PORTAL_ONE_SELECT and portal.*.cleanup == &PortalCleanup)
        portal.*.cleanup = &cleanupSelect;
}

// A CLOSE from any SPI frame (or SQL itself) can fail inside a subtransaction
// that catches the error. Observe the actual cleanup, not its caller: a READY
// portal without an executor is indistinguishable from an in-flight CLOSE.
fn cleanupSelect(portal: pg.Portal) callconv(.c) void {
    // PostgreSQL asserts this identity. Restore it before entering native code
    // so MarkPortalFailed can only call the original, now idempotent cleanup.
    portal.*.cleanup = &PortalCleanup;
    if (portal.*.status != pg.PORTAL_READY or portal.*.queryDesc == null) return PortalCleanup(portal);
    var context = err.Context.init();
    if (context.pg_try()) {
        defer context.deinit();
        return PortalCleanup(portal);
    }
    // PortalCleanup clears queryDesc before ExecutorFinish. Never persist a
    // damaged held portal or release its remaining resources as a success.
    if (cleaningSelect(portal)) pg.MarkPortalFailed(portal);
    err.pgRethrow();
    unreachable;
}

const CursorLink = struct {
    portal: pg.Portal,
    reset: *pg.MemoryContextCallback,
    next: ?*CursorLink,
    busy: bool = false,

    fn checkBusy(self: *const CursorLink) error{SPIPlanBusy}!void {
        if (self.busy) return error.SPIPlanBusy;
        if (self.portal != null) try checkPortalBusy(self.portal);
    }

    // SQL CLOSE can be followed by DECLARE reusing both name and address.
    // Invalidate this link when the original portal is destroyed, not on lookup.
    fn onPortalReset(arg: ?*anyopaque) callconv(.c) void {
        const self: *CursorLink = @ptrCast(@alignCast(arg orelse return));
        self.portal = null;
    }

    // A caught CLOSE error can leave a failed portal that still needs to
    // be dropped. Reject navigation without preventing explicit cleanup.
    fn readyPortal(self: *const CursorLink) error{SPIClosed}!pg.Portal {
        if (self.portal == null or self.portal.*.status != pg.PORTAL_READY) return error.SPIClosed;
        return self.portal;
    }

    fn closeNative(self: *CursorLink) !void {
        if (self.portal == null) return;
        self.busy = true;
        defer self.busy = false;
        try runCommand(pg.SPI_cursor_close, .{self.portal});
    }
};

// Successful native recovery restores the command's entry checkpoint for all
// enclosing frames/triggers. Do not enter another command with a pending error,
// including through legacy spi.exec, which does not call Session.frame().
inline fn runCommand(comptime f: anytype, args: anytype) err.ElogIndicator!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    if (active_frame) |frame| {
        if (frame.error_generation != err.errorGeneration()) return error.PGErrorStack;
    }
    const previous = executing_frame;
    executing_frame = active_frame;
    defer executing_frame = previous;
    return err.wrapCommand(f, args);
}

// PostgreSQL takes a C string, not a length. Never execute only a prefix.
fn checkStatement(statement: [:0]const u8) error{InvalidSqlText}!void {
    if (std.mem.findScalar(u8, statement, 0) != null) return error.InvalidSqlText;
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
        try current.checkReady();
        return current;
    }

    pub fn prepare(self: Session, comptime Params: type, statement: [:0]const u8) !Plan(Params) {
        return self.prepareWithOptions(Params, statement, pg.CURSOR_OPT_NO_SCROLL);
    }

    pub fn prepareScroll(self: Session, comptime Params: type, statement: [:0]const u8) !ScrollPlan(Params) {
        return .{ .inner = try self.prepareWithOptions(Params, statement, pg.CURSOR_OPT_SCROLL) };
    }

    /// DECLARE WITH HOLD is a utility command. Use a writable SPI context;
    /// the portal survives finish and a successful commit in this backend.
    pub fn openHold(self: Session, comptime Params: type, statement: [:0]const u8, params: Params) !HoldCursor {
        return .{ .serial = try self.declare(Params, statement, params, false) };
    }

    pub fn openHoldScroll(self: Session, comptime Params: type, statement: [:0]const u8, params: Params) !HoldScrollCursor {
        return .{ .serial = try self.declare(Params, statement, params, true) };
    }

    fn checkHold(self: Session) !void {
        if ((try self.frame()).transition) return error.SPITransitionPlan;
    }

    // Match SPI's error callback during the preliminary parse: positions
    // refer to the generated DECLARE, not the caller's surrounding SQL.
    fn declareError(arg: ?*anyopaque) callconv(.c) void {
        const sql: [*:0]const u8 = @ptrCast(arg.?);
        const position = pg.geterrposition();
        if (position > 0) {
            _ = pg.errposition(0);
            _ = pg.internalerrposition(position);
            _ = pg.internalerrquery(sql);
        } else {
            _ = pg.set_errcontext_domain(null);
            _ = pg.errcontext_msg("SQL statement \"%s\"", sql);
        }
    }

    fn declare(self: Session, comptime Params: type, statement: [:0]const u8, params: Params, scroll: bool) !u64 {
        try self.checkHold();
        try checkStatement(statement);
        var scratch = try mem.createAllocSetContext("pgzx SPI bind", .{ .parent = self.work });
        defer if (active_frame != null and active_frame.?.serial == self.serial) scratch.deinit();
        // A codec may run SQL or invalidate borrowed statement storage.
        const query_text = try scratch.allocator().dupe(u8, statement);
        const Impl = Prepared(Params, false);
        var types = try Impl.resolveParameters();
        const nested = try codec.NestedOids(Params).capture();
        var bind = try Impl.Bind.init(params, types, scratch.context());
        try self.checkHold();
        try Impl.checkOids(types, nested);
        try self.checkHold();

        const old = pg.MemoryContextSwitchTo(self.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        const owner = try HoldOwner.reserve();
        errdefer owner.release();
        const sql = try std.fmt.allocPrintSentinel(scratch.allocator(), "DECLARE {s} {s}SCROLL CURSOR WITH HOLD FOR {s}", .{ owner.name, if (scroll) "" else "NO ", query_text }, 0);
        {
            // Parse the exact bytes SPI will see, including any trailing commands.
            _ = pg.MemoryContextSwitchTo(scratch.context());
            defer _ = pg.MemoryContextSwitchTo(self.work);
            var context = pg.ErrorContextCallback{ .previous = pg.error_context_stack, .callback = declareError, .arg = sql.ptr };
            pg.error_context_stack = &context;
            defer pg.error_context_stack = context.previous;
            const RawList = @import("collections/list.zig").PointerListOf(pg.RawStmt);
            const trees = RawList.itemsOf(try err.wrap(pg.raw_parser, .{ sql.ptr, pg.RAW_PARSE_DEFAULT }));
            if (trees.len != 1 or trees[0].stmt.*.type != pg.T_DeclareCursorStmt) return error.SPINotCursor;
        }
        const status = try runCommand(pg.SPI_execute_with_args, .{
            sql.ptr,                                    @as(c_int, types.len),                     if (types.len == 0) null else &types,
            if (types.len == 0) null else &bind.values, if (types.len == 0) null else &bind.nulls, false,
            @as(c_long, 0),
        });
        try checkStatus(status);
        try self.checkHold();
        const portal = try err.wrap(pg.SPI_cursor_find, .{owner.name.ptr});
        if (portal == null or portal.*.status != pg.PORTAL_READY) return error.SPINotCursor;
        // A utility hook can replace the portal before SPI returns. Neither
        // adopt nor clean up a different declaration under our generated name.
        if (portal.*.sourceText == null or !std.mem.eql(u8, std.mem.span(portal.*.sourceText), sql)) return error.SPINotCursor;
        const mask = pg.CURSOR_OPT_HOLD | pg.CURSOR_OPT_SCROLL | pg.CURSOR_OPT_NO_SCROLL;
        const policy: c_int = if (scroll) pg.CURSOR_OPT_SCROLL else pg.CURSOR_OPT_NO_SCROLL;
        if (status != pg.SPI_OK_UTILITY or portal.*.strategy != pg.PORTAL_ONE_SELECT or
            portal.*.cursorOptions & mask != (pg.CURSOR_OPT_HOLD | policy))
        {
            try runCommand(pg.SPI_cursor_close, .{portal});
            return error.SPINotCursor;
        }
        guardClose(portal);
        pg.MemoryContextRegisterResetCallback(portal.*.portalContext, &owner.reset);
        owner.portal = portal;
        owner.busy = false;
        return owner.serial;
    }

    fn prepareWithOptions(self: Session, comptime Params: type, statement: [:0]const u8, cursor_options: c_int) !Plan(Params) {
        _ = try self.frame();
        try checkStatement(statement);
        var types = try Prepared(Params, false).resolveParameters();
        const nested = try codec.NestedOids(Params).capture();
        // Reserve all fallible metadata before creating the native owner.
        const serial = try reservePlan(&((try self.frame()).plans), self.work);
        errdefer if (findFrame(self.serial)) |live| {
            _ = removePlan(&live.plans, serial);
        };
        const old = pg.MemoryContextSwitchTo(self.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        const handle = try runCommand(pg.SPI_prepare_cursor, .{ statement.ptr, @as(c_int, types.len), if (types.len == 0) null else &types, cursor_options });
        try checkStatus(pg.SPI_result);
        if (handle == null) return error.SPIArgument;
        const owner = try self.frame();
        owner.plans.getPtr(serial).?.* = .{ .handle = handle };
        return .{ .session = self, .handle = handle, .serial = serial, .parameter_types = types, .nested_oids = nested };
    }

    pub fn query(self: Session, statement: [:0]const u8, options: ExecOptions) SPIError!Rows {
        _ = try self.frame();
        return execImpl(Rows, self, statement, options);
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

/// Internal trigger bridge: the restriction lives on the registered native
/// frame, never in the caller's copy of Session or in the statement text.
pub fn connectTransitions(data: *pg.TriggerData) !Session {
    const session = try connect();
    errdefer finish();
    const status = try runCommand(pg.SPI_register_trigger_data, .{data});
    if (status != pg.SPI_OK_TD_REGISTER) return error.SPIError;
    (try session.frame()).transition = true;
    return session;
}

// A transition frame stays on top of the native stack until abort. A report
// consumed by a native exception handler no longer requires deferred cleanup.
fn transitionAbortPending() bool {
    const frame = active_frame orelse return false;
    return frame.transition and err.hasReportSince(frame.error_generation);
}

/// Release rows, then cursors, then plans before finishing the session. Normal
/// finish also closes forgotten portals (SPI_finish alone does not). After a
/// backend error, do not resume SPI work: let PostgreSQL abort release portals.
/// Owning handles must not be copied. close() is fallible; use explicit `try`
/// on success. A deferred `close() catch {}` is safe when unwinding errors
/// captured by err.wrap (including other pgzx APIs): session-local Plan/Cursor
/// close returns PGErrorStack without touching backend resources. Do not ignore
/// that error and resume work. SavedPlan.close instead performs protected native
/// resource cleanup even with a pending error. With a pending backend error,
/// transition frames and their portals are released together by native abort.
/// A finish called inside a command or parameter encoder cannot pop its owner.
/// Raw backend longjmp/errors outside err.wrap cannot provide Zig cleanup.
/// When mixing APIs, match each nested native SPI_connect with native SPI_finish
/// and each managed connect with this finish, in stack order. Do not use managed
/// Session/Plan/Cursor operations while a raw native child frame is active.
/// Legacy native-only SPI_connect followed by this finish remains supported
/// when no managed frame is active; it must not close a raw child above one.
pub fn finish() void {
    if (active_frame) |frame| {
        // Never pop a command's frame from its own hooks. Once control has
        // returned, even a SELECT left without an executor by a caught SQL
        // CLOSE error must be dropped, not mistaken for reentrant cleanup.
        if (executing_frame == frame or frame.finishing) return;
        // SPI_finish drops queryEnv portals, including a PORTAL_DEFINED left
        // by a failed SPI_cursor_open. Dropping it would raise a second ERROR
        // before Zig cleanup completes. Let (sub)transaction abort pop this
        // frame and run onReset instead.
        if (transitionAbortPending()) return;
        if (frame.error_generation == err.errorGeneration()) {
            while (frame.cursors) |link| {
                link.checkBusy() catch return;
                link.closeNative() catch {
                    err.pgRethrow();
                    unreachable;
                };
                // Executor hooks can have opened another cursor at the head.
                if (frame.cursors == link) frame.cursors = link.next;
            }
        }
        // SPI_finish can itself drop query-environment portals before the
        // frame reset, including during error cleanup. Never pop it twice.
        frame.finishing = true;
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
    InvalidSqlText,
    SPIClosed,
    SPIWrongSession,
    SPIInvalidCount,
    SPINotCursor,
    SPIPlanBusy,
    SPITransitionPlan,
};

pub const PlanOptions = struct {
    read_only: bool = false,
    limit: c_long = 0,
};

/// Session-local, reusable prepared statement. Do not copy owning handles.
/// Bind fields map to $1, $2, ... in declaration order, including tuple fields.
/// Each operation releases its bind context; a portal copies its own parameters.
pub fn Plan(comptime Params: type) type {
    const Impl = Prepared(Params, false);
    return struct {
        session: Session,
        /// Native handle snapshot, not ownership authority; aliases can be stale.
        handle: pg.SPIPlanPtr,
        serial: u64,
        parameter_types: Impl.ParameterTypes,
        nested_oids: codec.NestedOids(Params),

        const Self = @This();

        pub fn query(self: *Self, params: Params, options: PlanOptions) !Rows {
            return Impl.execute(Rows, self.*, self.session, params, options);
        }

        pub fn queryTyped(self: *Self, comptime T: type, params: Params, options: PlanOptions) !RowsOf(T) {
            return (try self.query(params, options)).typed(T);
        }

        /// Return the SPI command status (not a row count), as spi.exec does.
        pub fn exec(self: *Self, params: Params, options: PlanOptions) !isize {
            return Impl.execute(isize, self.*, self.session, params, options);
        }

        pub fn cursor(self: *Self, params: Params, options: PlanOptions) !Cursor {
            return Impl.cursorIn(self.*, self.session, params, options);
        }

        /// Transfer native ownership, never copy a plan or retain its frame.
        /// Failed reservations/keep leave the session-local owner untouched.
        pub fn keep(self: *Self) !SavedPlan(Params) {
            if (self.serial == 0) return error.SPIClosed;
            const frame = try self.session.frame();
            const original = frame.plans.get(self.serial) orelse return error.SPIClosed;
            if (original.busy) return error.SPIPlanBusy;
            if (frame.transition) return error.SPITransitionPlan;
            const source = self.*;
            const handle = try Impl.begin(source.serial, source.session, .{});
            defer Impl.end(source.serial, source.session);
            const serial = try reservePlan(&saved_plans, pg.TopMemoryContext);
            errdefer _ = removePlan(&saved_plans, serial);
            const rc = try err.wrap(pg.SPI_keepplan, .{handle});
            try checkStatus(rc);
            if (rc != 0) return error.SPIError;
            // No fallible work after native transfer. Discard local metadata,
            // so no obsolete alias can free the now-backend-owned native plan.
            if (findFrame(source.session.serial)) |owner| _ = removePlan(&owner.plans, source.serial);
            self.serial = 0;
            self.handle = null;
            saved_plans.getPtr(serial).?.* = .{ .handle = handle };
            return .{ .serial = serial, .parameter_types = source.parameter_types, .nested_oids = source.nested_oids };
        }

        /// Idempotent even through stale copies. On PGErrorStack, leave local
        /// resources to SPI_finish/transaction abort rather than issuing cleanup.
        pub fn close(self: *Self) !void {
            return Impl.close(self);
        }
    };
}

/// Backend-local native statement, independent of its creating SPI connection.
/// Explicitly close it, including on error paths; do not copy owning handles.
/// Rows and forward-only cursors belong to the supplied execution session.
pub fn SavedPlan(comptime Params: type) type {
    const Impl = Prepared(Params, true);
    return struct {
        serial: u64,
        parameter_types: Impl.ParameterTypes,
        nested_oids: codec.NestedOids(Params),

        const Self = @This();

        pub fn query(self: *Self, session: Session, params: Params, options: PlanOptions) !Rows {
            return Impl.execute(Rows, self.*, session, params, options);
        }

        pub fn queryTyped(self: *Self, session: Session, comptime T: type, params: Params, options: PlanOptions) !RowsOf(T) {
            return (try self.query(session, params, options)).typed(T);
        }

        /// Return the SPI command status (not a row count), as spi.exec does.
        pub fn exec(self: *Self, session: Session, params: Params, options: PlanOptions) !isize {
            return Impl.execute(isize, self.*, session, params, options);
        }

        pub fn cursor(self: *Self, session: Session, params: Params, options: PlanOptions) !Cursor {
            return Impl.cursorIn(self.*, session, params, options);
        }

        /// Idempotent even through stale copies. Protected native resource
        /// cleanup needs no active SPI connection and preserves pending errors.
        pub fn close(self: *Self) !void {
            return Impl.close(self);
        }
    };
}

pub const ScrollCursorOptions = struct {
    read_only: bool = false,
};

/// Session-local scroll plan. Ownership and binding match Plan; do not copy it.
pub fn ScrollPlan(comptime Params: type) type {
    return struct {
        inner: Plan(Params),

        const Self = @This();

        pub fn cursor(self: *Self, params: Params, options: ScrollCursorOptions) !ScrollCursor {
            return .{ .inner = try self.inner.cursor(params, .{ .read_only = options.read_only }) };
        }

        pub fn keep(self: *Self) !SavedScrollPlan(Params) {
            return .{ .inner = try self.inner.keep() };
        }

        pub fn close(self: *Self) !void {
            return self.inner.close();
        }
    };
}

/// Backend-local scroll plan; each portal belongs to its execution session.
/// Close the retained owner explicitly and do not copy it.
pub fn SavedScrollPlan(comptime Params: type) type {
    return struct {
        inner: SavedPlan(Params),

        const Self = @This();

        pub fn cursor(self: *Self, session: Session, params: Params, options: ScrollCursorOptions) !ScrollCursor {
            return .{ .inner = try self.inner.cursor(session, params, .{ .read_only = options.read_only }) };
        }

        pub fn close(self: *Self) !void {
            return self.inner.close();
        }
    };
}

fn Prepared(comptime Params: type, comptime saved: bool) type {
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
        const ParameterTypes = [fields.len]pg.Oid;

        fn resolveParameters() !ParameterTypes {
            var types: ParameterTypes = undefined;
            inline for (info.field_types, 0..) |T, i| types[i] = try codec.resolve(T);
            return types;
        }
        const Bind = struct {
            values: [fields.len]pg.Datum,
            nulls: [fields.len]u8,

            fn init(params: Params, types: [fields.len]pg.Oid, context: pg.MemoryContext) !@This() {
                // Custom encoders may open and finish child sessions, but must
                // not pop the frame owning the destination before encode returns.
                const previous = executing_frame;
                executing_frame = active_frame;
                defer executing_frame = previous;
                var result: @This() = undefined;
                inline for (fields, 0..) |field, i| {
                    const value = try codec.encode(info.field_types[i], @field(params, field), types[i], context);
                    result.values[i] = value.value;
                    result.nulls[i] = if (value.isnull) 'n' else ' ';
                }
                return result;
            }
        };

        fn index(session: Session) !*PlanIndex {
            const frame = try session.frame();
            if (saved and frame.transition) return error.SPITransitionPlan;
            return if (saved) &saved_plans else &frame.plans;
        }

        fn begin(serial: u64, session: Session, options: PlanOptions) !pg.SPIPlanPtr {
            if (!saved and serial == 0) return error.SPIClosed;
            const owners = try index(session);
            const entry = owners.getPtr(serial) orelse return error.SPIClosed;
            if (entry.busy) return error.SPIPlanBusy;
            if (options.limit < 0) return error.SPIInvalidCount;
            entry.busy = true;
            return entry.handle;
        }

        fn end(serial: u64, session: Session) void {
            // A hook can leave another managed frame active. Release the original
            // guard by identity, not a pointer retained across extension code.
            const owners = if (saved) &saved_plans else if (findFrame(session.serial)) |frame| &frame.plans else return;
            if (owners.getPtr(serial)) |entry| entry.busy = false;
        }

        fn checkOids(types: ParameterTypes, nested: codec.NestedOids(Params)) !void {
            // Re-created named types must not silently rebind, even for NULL,
            // arrays or changed inner attributes with an unchanged outer OID.
            inline for (info.field_types, 0..) |T, i| {
                if (types[i] != try codec.resolve(T)) return error.SqlTypeMismatch;
            }
            try nested.validate();
        }

        fn checkTypes(self: anytype, session: Session) !void {
            _ = try index(session);
            try checkOids(self.parameter_types, self.nested_oids);
            _ = try index(session);
        }

        fn execute(comptime Result: type, self: anytype, session: Session, params: Params, options: PlanOptions) !Result {
            const handle = try begin(self.serial, session, options);
            defer end(self.serial, session);
            try checkTypes(self, session);
            var scratch = try mem.createAllocSetContext("pgzx SPI bind", .{ .parent = session.work });
            // An unbalanced hook can leave a child whose captured destination
            // is this bind context. Reject the frame below, but let the owning
            // SPI frame release scratch after that child has been unwound.
            defer if (active_frame != null and active_frame.?.serial == session.serial) scratch.deinit();
            var bind = try Bind.init(params, self.parameter_types, scratch.context());
            try checkTypes(self, session);
            // Never enter SPI with CurrentMemoryContext pointing into bind
            // scratch: err.wrap restores its entry context after the call.
            const old = pg.MemoryContextSwitchTo(session.work);
            defer _ = pg.MemoryContextSwitchTo(old);
            return runResult(Result, session, pg.SPI_execute_plan, .{ handle, if (fields.len == 0) null else &bind.values, if (fields.len == 0) null else &bind.nulls, options.read_only, options.limit });
        }

        fn cursorIn(self: anytype, session: Session, params: Params, options: PlanOptions) !Cursor {
            const handle = try begin(self.serial, session, options);
            defer end(self.serial, session);
            try checkTypes(self, session);
            const is_cursor = try err.wrap(pg.SPI_is_cursor_plan, .{handle});
            try checkStatus(pg.SPI_result);
            if (!is_cursor) return error.SPINotCursor;
            var scratch = try mem.createAllocSetContext("pgzx SPI bind", .{ .parent = session.work });
            // An unbalanced hook can leave a child whose captured destination
            // is this bind context. Reject the frame below, but let the owning
            // SPI frame release scratch after that child has been unwound.
            defer if (active_frame != null and active_frame.?.serial == session.serial) scratch.deinit();
            var bind = try Bind.init(params, self.parameter_types, scratch.context());
            try checkTypes(self, session);
            var bound = mem.MemoryContextAllocator.init(session.work, .{});
            const link = try bound.allocator().create(CursorLink);
            errdefer bound.allocator().destroy(link);
            const old = pg.MemoryContextSwitchTo(session.work);
            defer _ = pg.MemoryContextSwitchTo(old);
            const portal = try runCommand(pg.SPI_cursor_open, .{ @as([*c]const u8, null), handle, if (fields.len == 0) null else &bind.values, if (fields.len == 0) null else &bind.nulls, options.read_only });
            if (portal == null) {
                try checkStatus(pg.SPI_result);
                return error.SPIArgument;
            }
            if ((portal.*.cursorOptions & pg.CURSOR_OPT_SCROLL) != 0 and portal.*.strategy == pg.PORTAL_ONE_RETURNING) {
                var oid: pg.Oid = undefined;
                var typmod: i32 = undefined;
                // Native SCROLL can lose the direct DML RETURNING descriptor.
                // Reject before navigation could execute an unreadable write.
                if (!pg.pgzx_tuple_attribute(portal.*.tupDesc, 1, &oid, &typmod)) {
                    try runCommand(pg.SPI_cursor_close, .{portal});
                    return error.SPINotCursor;
                }
            }
            const frame = try session.frame();
            // The link belongs to SPI, the callback to the portal. Either
            // context can go first; the first reset severs the other side.
            const ctx = portal.*.portalContext;
            const reset: *pg.MemoryContextCallback = @ptrCast(@alignCast(try err.wrap(pg.MemoryContextAlloc, .{ ctx, @sizeOf(pg.MemoryContextCallback) })));
            reset.* = .{ .func = CursorLink.onPortalReset, .arg = link };
            link.* = .{ .portal = portal, .reset = reset, .next = frame.cursors };
            guardClose(portal);
            pg.MemoryContextRegisterResetCallback(ctx, reset);
            frame.cursors = link;
            return .{ .session = session, .link = link, .remaining = if (options.limit == 0) null else options.limit };
        }

        fn close(self: anytype) !void {
            if (self.serial == 0) return;
            const owners = if (saved) &saved_plans else &((try self.session.frame()).plans);
            const entry = owners.get(self.serial) orelse return;
            if (entry.busy) return error.SPIPlanBusy;
            _ = removePlan(owners, self.serial);
            self.serial = 0;
            if (!saved) self.handle = null;
            try freePlan(entry.handle);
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
        try link.checkBusy();
        link.busy = true;
        defer link.busy = false;
        if (count <= 0 or count >= std.math.maxInt(c_long)) return error.SPIInvalidCount;
        const portal = try link.readyPortal();
        const amount: c_long = @intCast(if (self.remaining) |left| @min(left, count) else count);
        if (amount == 0) return .{ .row = -1, .spi_frame = .{ .destination = self.session.destination, .work = self.session.work, .processed = 0, .tuptable = null } };
        const old = pg.MemoryContextSwitchTo(self.session.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        const batch = try runResult(Rows, self.session, pg.SPI_cursor_fetch, .{ portal, true, amount });
        if (self.remaining) |*left| left.* -= @intCast(pg.SPI_processed);
        return batch;
    }

    pub fn close(self: *Cursor) !void {
        const link = self.link orelse return;
        const frame = try self.session.frame();
        try link.checkBusy();
        // On ERROR the portal may still exist: leave its link for frame reset.
        try link.closeNative();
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

pub const CursorDirection = union(enum) {
    forward: u64,
    backward: u64,
    absolute: i64,
    relative: i64,
    forward_all,
    backward_all,

    fn native(self: CursorDirection) !struct { direction: pg.FetchDirection, count: c_long } {
        const max = std.math.maxInt(c_long);
        switch (self) {
            .forward, .backward => |n| if (n >= max) return error.SPIInvalidCount,
            .absolute, .relative => |n| if (n < -max or n > max) return error.SPIInvalidCount,
            .forward_all, .backward_all => {},
        }
        return .{
            .direction = switch (self) {
                .forward, .forward_all => pg.FETCH_FORWARD,
                .backward, .backward_all => pg.FETCH_BACKWARD,
                .absolute => pg.FETCH_ABSOLUTE,
                .relative => pg.FETCH_RELATIVE,
            },
            .count = switch (self) {
                .forward, .backward => |n| @intCast(n),
                .absolute, .relative => |n| @intCast(n),
                .forward_all, .backward_all => max,
            },
        };
    }
};

/// Native scrollable portal; PostgreSQL owns positioning and both boundaries.
/// Each fetch transfers an independent batch. Do not copy this owning handle.
pub const ScrollCursor = struct {
    inner: Cursor,

    pub fn fetch(self: *ScrollCursor, direction: CursorDirection) !Rows {
        return self.navigate(Rows, direction);
    }

    pub fn move(self: *ScrollCursor, direction: CursorDirection) !u64 {
        return self.navigate(u64, direction);
    }

    fn navigate(self: *ScrollCursor, comptime Result: type, direction: CursorDirection) !Result {
        const link = self.inner.link orelse return error.SPIClosed;
        _ = try self.inner.session.frame();
        try link.checkBusy();
        link.busy = true;
        defer link.busy = false;
        const native = try direction.native();
        const portal = try link.readyPortal();
        const old = pg.MemoryContextSwitchTo(self.inner.session.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        const args = .{ portal, native.direction, native.count };
        if (Result == Rows) return runResult(Rows, self.inner.session, pg.SPI_scroll_cursor_fetch, args);
        try runCommand(pg.SPI_scroll_cursor_move, args);
        return pg.SPI_processed;
    }

    pub fn close(self: *ScrollCursor) !void {
        return self.inner.close();
    }
};

// Stable callback records, independent of both SPI frames and the movable
// index. Persistence deletes portalContext's children, not its own callbacks.
const HoldOwner = struct {
    serial: u64,
    buffer: [pg.NAMEDATALEN]u8 = undefined,
    name: [:0]const u8 = undefined,
    portal: pg.Portal = null,
    busy: bool = true,
    reset: pg.MemoryContextCallback,

    var last_serial: u64 = 0;
    var live: std.array_hash_map.Auto(u64, *HoldOwner) = .empty;

    fn reserve() !*HoldOwner {
        var top = mem.MemoryContextAllocator.init(pg.TopMemoryContext, .{});
        const owner = try top.allocator().create(HoldOwner);
        owner.* = .{ .serial = 0, .reset = .{ .func = onReset, .arg = owner } };
        errdefer owner.release();
        while (true) {
            last_serial += 1;
            owner.serial = last_serial;
            owner.name = try std.fmt.bufPrintSentinel(&owner.buffer, "pgzx_hold_{d}", .{owner.serial}, 0);
            if (try err.wrap(pg.SPI_cursor_find, .{owner.name.ptr}) == null) break;
        }
        try live.putNoClobber(top.allocator(), owner.serial, owner);
        return owner;
    }

    fn onReset(arg: ?*anyopaque) callconv(.c) void {
        const owner: *HoldOwner = @ptrCast(@alignCast(arg));
        owner.release();
    }

    fn release(self: *HoldOwner) void {
        var top = mem.MemoryContextAllocator.init(pg.TopMemoryContext, .{});
        _ = live.swapRemove(self.serial);
        if (live.count() == 0) {
            live.deinit(top.allocator());
            live = .empty;
        }
        top.allocator().destroy(self);
    }

    const Command = union(enum) { fetch: CursorDirection, move: CursorDirection, close };

    fn run(serial: u64, session: Session, command: Command) !?Rows {
        const owner = live.get(serial) orelse {
            if (command == .close) return null;
            return error.SPIClosed;
        };
        try session.checkHold();
        if (owner.busy) return error.SPIPlanBusy;
        const old = pg.MemoryContextSwitchTo(session.work);
        defer _ = pg.MemoryContextSwitchTo(old);
        const portal = try err.wrap(pg.SPI_cursor_find, .{owner.name.ptr});
        if (portal == null or portal != owner.portal) return error.SPIClosed;
        try checkPortalBusy(portal);
        owner.busy = true;
        // Close can free the record; nested commands can relocate the index.
        defer if (live.get(serial)) |current| {
            current.busy = false;
        };
        switch (command) {
            .close => try runCommand(pg.SPI_cursor_close, .{portal}),
            .fetch, .move => |direction| {
                if (portal.*.status != pg.PORTAL_READY) return error.SPIClosed;
                const native = try direction.native();
                const args = .{ portal, native.direction, native.count };
                if (command == .fetch) return try runResult(Rows, session, pg.SPI_scroll_cursor_fetch, args);
                try runCommand(pg.SPI_scroll_cursor_move, args);
            },
        }
        return null;
    }
};

/// Backend-owned forward cursor. Do not copy; close explicitly. Each batch
/// belongs to the supplied session, not to the portal or its creating frame.
pub const HoldCursor = struct {
    serial: u64,

    pub fn fetch(self: *HoldCursor, session: Session, count: i64) !Rows {
        if (count <= 0) return error.SPIInvalidCount;
        return (try HoldOwner.run(self.serial, session, .{ .fetch = .{ .forward = @intCast(count) } })).?;
    }

    pub fn close(self: *HoldCursor, session: Session) !void {
        _ = try HoldOwner.run(self.serial, session, .close);
        self.serial = 0;
    }
};

/// Like HoldCursor, with native SCROLL positioning. Commit may re-evaluate
/// volatile expressions when PostgreSQL materializes the complete result.
pub const HoldScrollCursor = struct {
    serial: u64,

    pub fn fetch(self: *HoldScrollCursor, session: Session, direction: CursorDirection) !Rows {
        return (try HoldOwner.run(self.serial, session, .{ .fetch = direction })).?;
    }

    pub fn move(self: *HoldScrollCursor, session: Session, direction: CursorDirection) !u64 {
        _ = try HoldOwner.run(self.serial, session, .{ .move = direction });
        return pg.SPI_processed;
    }

    pub fn close(self: *HoldScrollCursor, session: Session) !void {
        _ = try HoldOwner.run(self.serial, session, .close);
        self.serial = 0;
    }
};

pub fn exec(sql: [:0]const u8, options: ExecOptions) SPIError!isize {
    return execImpl(isize, null, sql, options);
}

// Reserve before executing a write or advancing a portal. A Zig allocation
// failure cannot undo either. Status-only exec never transfers a batch.
fn runResult(comptime Result: type, session: ?Session, comptime command: anytype, args: anytype) SPIError!Result {
    const guard = if (Result == Rows and pg.IsSubTransaction()) try BatchGuard.create(session.?) else null;
    errdefer if (guard) |unused| pg.pfree(unused);
    const status = try runCommand(command, args);
    if (@TypeOf(status) != void) try checkStatus(status);
    if (Result == Rows) return Rows.init(session.?, guard);
    if (pg.SPI_tuptable) |tt| pg.SPI_freetuptable(tt);
    return @intCast(status);
}

fn execImpl(comptime Result: type, session: ?Session, sql: [:0]const u8, options: ExecOptions) SPIError!Result {
    // Legacy spi.exec does not pass through Session.frame().
    if (active_frame) |frame| try frame.checkReady();
    try checkStatement(sql);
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

        return runResult(Result, session, pg.SPI_execute_with_args, .{
            sql.ptr,
            @as(c_int, @intCast(n)),
            @constCast(args.types.ptr),
            values,
            nulls,
            options.read_only,
            options.limit,
        });
    }
    return runResult(Result, session, pg.SPI_execute, .{ sql.ptr, options.read_only, options.limit });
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

    fn init(session: Session, reserved: ?*BatchGuard) Rows {
        var frame = SPIFrame.get(session);
        if (reserved) |guard| {
            // AtEOSubXact_SPI may free the table without closing its session
            // or portal. Track the native lifetime: RELEASE keeps the batch.
            if (frame.tuptable) |table| {
                guard.* = .{ .reset = .{ .func = BatchGuard.onReset, .arg = guard } };
                pg.MemoryContextRegisterResetCallback(table.tuptabcxt, &guard.reset);
                frame.guard = guard;
            } else pg.pfree(guard);
        }
        return .{ .row = -1, .spi_frame = frame };
    }

    /// Transfer this batch to one owning iterator; deinitialize only that owner.
    pub fn typed(self: Rows, comptime T: type) RowsOf(T) {
        return RowsOf(T).init(self);
    }

    fn ownedSPIFrame(self: Rows) OwnedSPIFrameRows(Rows) {
        return OwnedSPIFrameRows(Rows).init(self);
    }

    pub fn deinit(self: *Rows) void {
        if (self.scratch) |*scratch| scratch.deinit();
        self.scratch = null;
        if (self.spi_frame.liveTable()) |tt| {
            // SPI_freetuptable only searches the native top frame. While a
            // failed trigger is unwinding, abort owns its and outer tables.
            if (!transitionAbortPending()) pg.SPI_freetuptable(tt);
        }
        if (self.spi_frame.guard) |guard| {
            // If cleanup is deferred to abort, its callback is still linked.
            // The session owns that record until its context is released.
            if (!guard.live) pg.pfree(guard);
            self.spi_frame.guard = null;
        }
        self.spi_frame.tuptable = null;
        self.spi_frame.processed = 0;
        self.row = -1;
    }

    pub fn next(self: *Rows) bool {
        if (self.scratch) |*scratch| scratch.reset();
        const next_idx = self.row + 1;
        if (self.spi_frame.liveTable() == null or next_idx >= self.spi_frame.processed) {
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

    /// Views expire at next() (including EOF), deinit(), or rollback of the
    /// subtransaction that owns this batch, whichever comes first. Use get()
    /// before rollback to retain a copy in a surviving caller context.
    /// Keep Rows in place. Detoasting may allocate in borrowed scratch.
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

// Stable across iterator moves. The tuple context is a child of session.work.
const BatchGuard = struct {
    live: bool = true,
    reset: pg.MemoryContextCallback,

    fn create(session: Session) error{OutOfMemory}!*BatchGuard {
        const root = @import("root");
        if (@hasDecl(root, "pgzx_test_fail_batch_guard") and root.pgzx_test_fail_batch_guard) return error.OutOfMemory;
        var bound = mem.MemoryContextAllocator.init(session.work, .{});
        return bound.allocator().create(BatchGuard);
    }

    fn onReset(arg: ?*anyopaque) callconv(.c) void {
        const self: *BatchGuard = @ptrCast(@alignCast(arg));
        self.live = false;
    }
};

// Captured SPI state for a Session's current execution frame.
const SPIFrame = struct {
    destination: pg.MemoryContext,
    work: pg.MemoryContext,
    processed: u64,
    tuptable: ?*pg.SPITupleTable,
    guard: ?*BatchGuard = null,

    fn liveTable(self: SPIFrame) ?*pg.SPITupleTable {
        if (self.guard) |guard| if (!guard.live) return null;
        return self.tuptable;
    }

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
    const table = frame.liveTable() orelse return error.SPIInvalidRowIndex;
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

    pub fn testFrameResetBeforeTransitionChild() !void {
        // Abort can reset a non-atomic portal before the atomic child under
        // TopTransactionContext. Keep the records alive to test either order
        // without ever following a freed parent if unlinking regresses.
        const outer = active_frame;
        defer active_frame = outer;
        var parent = std.mem.zeroInit(SessionFrame, .{ .parent = outer });
        var child = std.mem.zeroInit(SessionFrame, .{ .parent = &parent, .transition = true });
        var portal = try mem.createAllocSetContext("test portal", .{ .parent = pg.CurrentMemoryContext });
        defer portal.deinit();
        var transaction = try mem.createAllocSetContext("test transaction", .{ .parent = pg.CurrentMemoryContext });
        defer transaction.deinit();
        parent.reset = .{ .func = SessionFrame.onReset, .arg = &parent };
        child.reset = .{ .func = SessionFrame.onReset, .arg = &child };
        pg.MemoryContextRegisterResetCallback(portal.context(), &parent.reset);
        pg.MemoryContextRegisterResetCallback(transaction.context(), &child.reset);
        active_frame = &child;
        pg.MemoryContextReset(portal.context());
        try std.testing.expect(active_frame == &child and child.parent == outer);
        pg.MemoryContextReset(transaction.context());
        try std.testing.expect(active_frame == outer);
    }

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
