const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const function = @import("function.zig");
const Bytea = @import("bytea.zig").Bytea;
const fmgr = @import("../fmgr.zig");
const err = @import("../err.zig");
const mem = @import("../mem.zig");
const ordinary = @import("aggregate.zig");
const Inverse = @import("moving.zig").Inverse;

/// Mutable group state, not a SQL scalar. Do not retain this wrapper or its
/// allocator. Copy borrowed inputs/nested combine data with allocator() before
/// retaining them. Native context reset frees memory, not arbitrary T resources.
pub fn AggregateState(comptime T: type) type {
    if (@typeInfo(T) != .@"struct") @compileError("pgzx.sql: AggregateState requires a concrete struct");
    return struct {
        value: ?T = null,
        memory: mem.MemoryContextAllocator,

        // The executor context is shared by many HashAggregate keys. Only
        // track allocations made through this state's allocator, so clearing
        // one key never resets its neighbours. Context reset needs no walk.
        chunks: std.AutoHashMapUnmanaged(usize, void) = .empty,

        pub const Value = T;
        pub fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            } };
        }

        fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const backing = self.memory.allocator();
            const ptr = backing.rawAlloc(n, alignment, ra) orelse return null;
            self.chunks.put(backing, @intFromPtr(ptr), {}) catch {
                backing.rawFree(ptr[0..n], alignment, ra);
                return null;
            };
            return ptr;
        }

        fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.memory.allocator().rawResize(bytes, alignment, n, ra);
        }

        fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
            return if (resize(ctx, bytes, alignment, n, ra)) bytes.ptr else null;
        }

        fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const removed = self.chunks.remove(@intFromPtr(bytes.ptr));
            std.debug.assert(removed);
            self.memory.allocator().rawFree(bytes, alignment, ra);
        }

        fn clear(self: *@This()) void {
            var keys = self.chunks.keyIterator();
            while (keys.next()) |address| pg.pfree(@ptrFromInt(address.*));
            self.chunks.deinit(self.memory.allocator());
            self.chunks = .empty;
            self.value = null;
        }
    };
}

fn info(comptime callback: anytype) std.builtin.Type.Fn {
    const f = switch (@typeInfo(@TypeOf(callback))) {
        .@"fn" => |f| f,
        else => @compileError("pgzx.sql: expected a function callback"),
    };
    if (f.is_generic or f.attrs.varargs) @compileError("pgzx.sql: managed aggregate callback must be concrete");
    return f;
}

fn resultType(comptime callback: anytype) type {
    const R = info(callback).return_type orelse @compileError("pgzx.sql: unresolved managed aggregate result");
    return if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
}

fn parameters(comptime callback: anytype) []const type {
    const f = info(callback);
    var types: [f.param_types.len]type = undefined;
    var count: usize = 0;
    var injected = false;
    for (f.param_types) |param| {
        const T = param orelse @compileError("pgzx.sql: unresolved managed aggregate argument");
        if (T == pg.FunctionCallInfo) {
            if (injected) @compileError("pgzx.sql: repeated FunctionCallInfo");
            injected = true;
        } else {
            types[count] = T;
            count += 1;
        }
    }
    const saved = types[0..count].*;
    return &saved;
}

pub fn stateType(comptime step: anytype) ?type {
    const p = parameters(step);
    if (p.len == 0) return null;
    const P = switch (@typeInfo(p[0])) {
        .pointer => |ptr| ptr,
        else => return null,
    };
    if (P.size != .one or p[0] != *P.child or @typeInfo(P.child) != .@"struct" or !@hasDecl(P.child, "Value")) return null;
    if (@TypeOf(P.child.Value) != type or P.child != AggregateState(P.child.Value)) return null;
    return P.child.Value;
}

/// Role-only SQL metadata. internal deliberately has no codec.Descriptor/Kind
/// and cannot enter describe(), scalar conversion, SPI or ordinary DDL types.
pub const NativeType = union(enum) {
    internal,
    sql: codec.Descriptor,

    pub fn resolve(self: NativeType) !pg.Oid {
        return switch (self) {
            .internal => pg.INTERNALOID,
            .sql => |d| d.resolve(),
        };
    }
};

pub const Role = enum { step, combine, final, serial, deserial, inverse };

fn nativeSignature(comptime input_types: []const NativeType, comptime result_type: NativeType, comptime is_strict: bool) type {
    const args = input_types[0..input_types.len].*;
    const ret = result_type;
    const required = is_strict;
    return struct {
        pub const inputs = args;
        pub const result = ret;
        pub const allows_null_input = !required;
        pub const strict = required;
    };
}

/// Reflect only types, never callback bodies. inputs are the ordinary SQL
/// arguments and final.result.sql is the ordinary output dependency for DDL.
pub fn plainSignature(comptime callbacks: anytype, comptime T: type) type {
    const M = AggregateState(T);
    const step_params = parameters(callbacks.step.func);
    if (step_params.len == 0 or step_params[0] != *M or resultType(callbacks.step.func) != void)
        @compileError("pgzx.sql: managed step requires (*AggregateState(T), SQL inputs...) -> void or !void");
    var sql_inputs: [step_params.len - 1]codec.Descriptor = undefined;
    var native_inputs: [step_params.len]NativeType = undefined;
    native_inputs[0] = .internal;
    for (step_params[1..], 0..) |A, i| {
        const d = codec.describe(A) orelse @compileError("pgzx.sql: managed step argument has no SQL type");
        if (d.kind == .void_result) @compileError("pgzx.sql: managed step argument has no SQL type: void");
        sql_inputs[i] = d;
        native_inputs[i + 1] = .{ .sql = d };
    }
    const final_params = parameters(callbacks.final.func);
    if (final_params.len != 1 or final_params[0] != ?*const T)
        @compileError("pgzx.sql: managed final requires (?*const T) -> SQL scalar");
    const output = codec.describe(resultType(callbacks.final.func)) orelse @compileError("pgzx.sql: managed final result has no SQL type");
    if (output.kind == .void_result) @compileError("pgzx.sql: managed final must return a SQL scalar");
    const input_descriptors = sql_inputs;
    const Step = nativeSignature(&native_inputs, .internal, false);
    return struct {
        pub const State = T;
        pub const managed = true;
        pub const state: NativeType = .internal;
        pub const inputs = input_descriptors;
        pub const step = Step;
        pub const final = nativeSignature(&.{.internal}, .{ .sql = output }, false);
    };
}

pub fn movingSignature(comptime callbacks: anytype, comptime T: type) type {
    if (!@hasField(@TypeOf(callbacks), "final")) @compileError("pgzx.sql: managed moving state requires final");
    const Base = plainSignature(callbacks, T);
    const p = parameters(callbacks.inverse.func);
    if (p.len == 0 or p[0] != *AggregateState(T))
        @compileError("pgzx.sql: managed inverse requires matching *AggregateState(T)");
    if (resultType(callbacks.inverse.func) != Inverse(void))
        @compileError("pgzx.sql: managed inverse must return exact Inverse(void) or !Inverse(void)");
    if (p.len != Base.step.inputs.len) @compileError("pgzx.sql: moving step and inverse arguments must match");
    var native_inputs: [p.len]NativeType = undefined;
    native_inputs[0] = .internal;
    for (p[1..], Base.inputs, 1..) |A, expected, i| {
        const d = codec.describe(A) orelse @compileError("pgzx.sql: managed inverse argument has no SQL type");
        if (!d.sameType(expected)) @compileError("pgzx.sql: moving step and inverse arguments must match");
        native_inputs[i] = .{ .sql = d };
    }
    const InverseCall = nativeSignature(&native_inputs, .internal, false);
    return struct {
        pub const State = T;
        pub const managed = true;
        pub const state = Base.state;
        pub const inputs = Base.inputs;
        pub const step = Base.step;
        pub const final = Base.final;
        pub const inverse = InverseCall;
    };
}

pub fn signature(comptime callbacks: anytype, comptime T: type) type {
    const Base = plainSignature(callbacks, T);
    const M = AggregateState(T);
    const combine_params = parameters(callbacks.combine.func);
    if (combine_params.len != 2 or combine_params[0] != *M or combine_params[1] != ?*const T or resultType(callbacks.combine.func) != void)
        @compileError("pgzx.sql: managed combine requires (*AggregateState(T), ?*const T) -> void or !void");
    const serial_params = parameters(callbacks.serial.func);
    if (serial_params.len != 1 or serial_params[0] != *const T or resultType(callbacks.serial.func) != []const u8)
        @compileError("pgzx.sql: managed serial requires (*const T) -> []const u8 or ![]const u8");
    const deserial_params = parameters(callbacks.deserial.func);
    if (deserial_params.len != 1 or deserial_params[0] != []const u8 or resultType(callbacks.deserial.func) != T)
        @compileError("pgzx.sql: managed deserial requires ([]const u8) -> T or !T");
    const Combine = nativeSignature(&.{ .internal, .internal }, .internal, false);
    const Serial = nativeSignature(&.{.internal}, .{ .sql = codec.describe(Bytea).? }, true);
    const Deserial = nativeSignature(&.{ .{ .sql = codec.describe(Bytea).? }, .internal }, .internal, true);
    return struct {
        pub const State = T;
        pub const managed = true;
        pub const state: NativeType = .internal;
        pub const inputs = Base.inputs;
        pub const step = Base.step;
        pub const combine = Combine;
        pub const final = Base.final;
        pub const serial = Serial;
        pub const deserial = Deserial;
    };
}

fn Box(comptime T: type) type {
    return struct {
        state: AggregateState(T),
        // Only group-owned boxes are mutable; deserial boxes are temporary.
        owner: pg.MemoryContext,
        reset: pg.MemoryContextCallback,
        next_free: ?*Self = null,

        const Self = @This();
        // Backend-local, exact Zig type identity. Check membership BEFORE any
        // pointer cast/dereference; a magic word at an arbitrary address is unsafe.
        var live: std.AutoHashMapUnmanaged(usize, void) = .empty;

        // PG15–18 cannot unregister embedded reset callbacks. Reuse cleared
        // slots in their original context instead of freeing the callback or
        // retaining a new slot on every NULL → value → NULL cycle.
        var spare: std.AutoHashMapUnmanaged(usize, *Self) = .empty;

        fn onReset(data: ?*anyopaque) callconv(.c) void {
            const box: *Self = @ptrCast(@alignCast(data.?));
            if (box.owner != null) _ = spare.remove(@intFromPtr(box.owner));
            _ = live.remove(@intFromPtr(box));
            if (live.count() == 0) {
                live.deinit(std.heap.c_allocator);
                live = .empty;
                spare.deinit(std.heap.c_allocator);
                spare = .empty;
            }
        }

        fn recycle(self: *Self) !void {
            const entry = try spare.getOrPut(std.heap.c_allocator, @intFromPtr(self.owner));
            self.next_free = if (entry.found_existing) entry.value_ptr.* else null;
            entry.value_ptr.* = self;
        }

        fn create(state: AggregateState(T), owner: pg.MemoryContext) !*Self {
            if (owner != null) {
                const key = @intFromPtr(owner);
                if (spare.getPtr(key)) |head| {
                    const box = head.*;
                    if (box.next_free) |next| head.* = next else _ = spare.remove(key);
                    box.next_free = null;
                    box.state = state;
                    return box;
                }
            }
            var bound = state.memory;
            const allocation = try function.allocState(Self, &bound);
            errdefer bound.allocator().free(allocation.storage);
            const box = allocation.ptr;
            box.* = .{ .state = state, .owner = owner, .reset = .{ .func = onReset, .arg = box } };
            try live.put(std.heap.c_allocator, @intFromPtr(box), {});
            // No fallible work between registry insertion and native cleanup.
            // Embedded callback dies with its context; no unregister API needed
            // (including PostgreSQL 15-18).
            pg.MemoryContextRegisterResetCallback(state.memory.ctx, &box.reset);
            return box;
        }

        fn checked(nd: pg.NullableDatum) !?*Self {
            if (nd.isnull) return null;
            if (!live.contains(nd.value)) return error.SqlTypeMismatch;
            const box: *Self = @ptrFromInt(nd.value);
            if (box.state.value == null) return error.SqlTypeMismatch;
            return box;
        }

        fn value(box: ?*Self) ?*const T {
            return if (box) |b| if (b.state.value) |*v| v else null else null;
        }
    };
}

fn call(comptime callback: anytype, fcinfo: pg.FunctionCallInfo, values: anytype) !resultType(callback) {
    var args: std.meta.ArgsTuple(@TypeOf(callback)) = undefined;
    comptime var index: usize = 0;
    inline for (0..args.len) |i| {
        if (@TypeOf(args[i]) == pg.FunctionCallInfo) {
            args[i] = fcinfo;
        } else {
            args[i] = values[index];
            index += 1;
        }
    }
    return function.callChecked(resultType(callback), callback, args);
}

pub inline fn register(comptime callbacks: anytype, comptime S: type) void {
    inline for (.{ Role.step, .combine, .final, .serial, .deserial }) |role| {
        registerRole(@field(callbacks, @tagName(role)), S, role, .aggregate);
    }
}

pub inline fn registerRole(comptime callback: anytype, comptime S: type, comptime role: Role, comptime policy: ordinary.CallContext) void {
    const Wrapper = struct {
        fn invokeNative(fcinfo: pg.FunctionCallInfo) callconv(.c) pg.Datum {
            const nd = invokeWithContext(callback.func, S, role, fcinfo, policy) catch |e| function.raiseSql(e);
            fcinfo.*.isnull = nd.isnull;
            return if (nd.isnull) 0 else nd.value;
        }
    };
    function.exportCallback(callback.symbol, &Wrapper.invokeNative);
}

pub fn invoke(comptime callback: anytype, comptime S: type, comptime role: Role, fcinfo: pg.FunctionCallInfo) !pg.NullableDatum {
    return invokeWithContext(callback, S, role, fcinfo, .aggregate);
}

pub fn invokeWithContext(comptime callback: anytype, comptime S: type, comptime role: Role, fcinfo: pg.FunctionCallInfo, comptime policy: ordinary.CallContext) !pg.NullableDatum {
    if (fcinfo == null) return error.SqlTypeMismatch;
    // Do not request curaggcontext here: serial/deserial need only native
    // aggregate membership, and it need not exist during their executor calls.
    const context = try err.wrap(pg.AggCheckCallContext, .{ fcinfo, @as([*c]pg.MemoryContext, null) });
    const allowed = switch (policy) {
        .aggregate => context == pg.AGG_CONTEXT_AGGREGATE,
        .aggregate_or_window => context == pg.AGG_CONTEXT_AGGREGATE or context == pg.AGG_CONTEXT_WINDOW,
        .window => context == pg.AGG_CONTEXT_WINDOW,
    };
    if (!allowed or ((role == .combine or role == .serial or role == .deserial) and context != pg.AGG_CONTEXT_AGGREGATE))
        return error.SqlAggregateContext;
    const Native = @field(S, @tagName(role));
    const declared = try function.validateCall(Native, fcinfo, false);
    defer declared.deinit();
    if (declared.result_oid != try Native.result.resolve()) return error.SqlTypeMismatch;
    const B = Box(S.State);
    const destination = pg.CurrentMemoryContext;
    const null_result = pg.NullableDatum{ .value = 0, .isnull = true };
    if (role == .deserial) {
        const dummy = try fmgr.args.mustGetArgNullable(fcinfo, 1);
        if (dummy.isnull or dummy.value != 0) return error.SqlTypeMismatch;
        const bytes = try codec.decode(Bytea, try fmgr.args.mustGetArgNullable(fcinfo, 0), declared.input_oids[0], .argument);
        const value = try call(callback, fcinfo, .{bytes.bytes()});
        const box = try B.create(.{ .value = value, .memory = mem.MemoryContextAllocator.init(destination, .{}) }, null);
        return .{ .value = @intFromPtr(box), .isnull = false };
    }
    const left = try B.checked(try fmgr.args.mustGetArgNullable(fcinfo, 0));
    if (role == .final) {
        const R = resultType(callback);
        return codec.encode(R, try call(callback, fcinfo, .{B.value(left)}), declared.result_oid, destination);
    }
    if (role == .serial) {
        const value = B.value(left) orelse return error.UnexpectedNullValue;
        const bytes = try call(callback, fcinfo, .{value});
        return codec.encode(Bytea, try Bytea.fromSlice(bytes), declared.result_oid, destination);
    }
    const right = if (role == .combine) try B.checked(try fmgr.args.mustGetArgNullable(fcinfo, 1)) else null;
    const group = if (context == pg.AGG_CONTEXT_WINDOW) pg.pgzx_window_context(fcinfo) else pg.pgzx_aggregate_context(fcinfo);
    if (group == null) return error.SqlAggregateContext;
    if (left) |box| if (box.owner != group) return error.SqlTypeMismatch;
    if (role == .inverse and left == null) return error.UnexpectedNullValue;

    // HashAggregate recursively accounts for group memory on every key
    // insertion. One child context per key would make that quadratic.
    var initial = AggregateState(S.State){ .memory = mem.MemoryContextAllocator.init(group, .{}) };
    const state = if (left) |b| &b.state else &initial;
    errdefer state.clear();
    if (role == .combine) {
        try call(callback, fcinfo, .{ state, B.value(right) });
    } else {
        var args: std.meta.ArgsTuple(@TypeOf(callback)) = undefined;
        comptime var index: u32 = 0;
        inline for (0..args.len) |i| {
            const A = @TypeOf(args[i]);
            if (A == pg.FunctionCallInfo) {
                args[i] = fcinfo;
            } else if (A == *AggregateState(S.State)) {
                args[i] = state;
                index += 1;
            } else {
                args[i] = try codec.decode(A, try fmgr.args.mustGetArgNullable(fcinfo, index), declared.input_oids[index], .argument);
                index += 1;
            }
        }
        const result = try function.callChecked(resultType(callback), callback, args);
        if (role == .inverse) switch (result) {
            .restart => return null_result,
            .applied => {},
        };
    }
    if (policy == .window and state.value == null) return error.UnexpectedNullValue;
    if (state.value == null) {
        if (left) |box| try box.recycle();
        state.clear();
        return null_result;
    }
    const box = left orelse try B.create(initial, group);
    return .{ .value = @intFromPtr(box), .isnull = false };
}
