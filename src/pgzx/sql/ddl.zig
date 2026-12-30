const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const named = @import("named.zig");
const scalar = @import("function.zig");
const sets = @import("set.zig");
const streams = @import("stream.zig");
const aggregates = @import("aggregate.zig");
const partial = @import("parallel.zig");
const moving = @import("moving.zig");
const NativeType = @import("aggregate_state.zig").NativeType;
const custom = @import("custom.zig");
const triggers = @import("trigger.zig");
const event_trigger = @import("event_trigger.zig");

/// Omitted policies stay omitted in SQL; declarations never infer safety/grants.
pub const FunctionOptions = struct {
    strict: bool = false,
    volatility: ?enum { immutable, stable, @"volatile" } = null,
    parallel: ?enum { safe, restricted, unsafe } = null,
};
pub const AggregateOptions = struct {
    initial: ?[]const u8 = null,
    step: FunctionOptions = .{},
    final: FunctionOptions = .{},
};

pub const ParallelAggregateOptions = struct {
    initial: ?[]const u8 = null,
    parallel: enum { safe, restricted, unsafe } = .unsafe,
    step: FunctionOptions = .{},
    combine: FunctionOptions = .{},
    final: FunctionOptions = .{},
    serial: ?FunctionOptions = null,
    deserial: ?FunctionOptions = null,
};

pub const MovingAggregateOptions = struct {
    plain: struct {
        initial: ?[]const u8 = null,
        step: FunctionOptions = .{},
        final: FunctionOptions = .{},
        combine: ?FunctionOptions = null,
        serial: ?FunctionOptions = null,
        deserial: ?FunctionOptions = null,
    } = .{},
    moving: struct {
        initial: ?[]const u8 = null,
        step: FunctionOptions = .{},
        inverse: FunctionOptions = .{},
        final: ?FunctionOptions = null,
    } = .{},
    parallel: enum { safe, restricted, unsafe } = .unsafe,
};

pub const EventTriggerOptions = struct {
    event: event_trigger.EventTrigger.Event,
    tags: ?[]const []const u8 = null,
};

const Kind = enum { definition, base, function, set, stream, aggregate, parallel_aggregate, moving_aggregate, trigger, event_trigger, event_binding, requires };
const Name = struct {
    name: []const u8,
    schema: ?[]const u8 = null,
    extension: ?[]const u8 = null,
};
const Call = struct {
    name: Name,
    symbol: []const u8,
    inputs: []const NativeType,
    outputs: []const NativeType,
    columns: ?[]const []const u8 = null,
    set: bool = false,
    result_kind: enum { normal, trigger, event_trigger } = .normal,
    options: FunctionOptions = .{},
};

pub fn define(comptime T: type) type {
    const d = codec.describe(T) orelse @compileError("pgzx.sql.ddl: define requires an enum or composite");
    if (d.nullable or (d.kind != .named_enum and d.kind != .named_composite))
        @compileError("pgzx.sql.ddl: define requires an enum or composite");
    return struct {
        pub const kind = Kind.definition;
        pub const Type = T;
        pub const calls: [0]Call = .{};
    };
}

pub fn base(comptime T: type, comptime in_symbol: []const u8, comptime out_symbol: []const u8) type {
    const d = codec.describe(T) orelse @compileError("pgzx.sql.ddl: base requires sql.Custom");
    if (d.nullable or d.kind != .custom) @compileError("pgzx.sql.ddl: base requires sql.Custom");
    _ = custom.storageLayout(T);
    const IO = custom.io(T);
    return struct {
        pub const kind = Kind.base;
        pub const Type = T;
        pub const calls: [2]Call = .{
            scalarCall(supportName(T.identity, in_symbol), in_symbol, scalar.signature(IO.input), .{ .strict = true }),
            scalarCall(supportName(T.identity, out_symbol), out_symbol, scalar.signature(IO.output), .{ .strict = true }),
        };
    };
}

pub fn function(comptime name: []const u8, comptime symbol: []const u8, comptime callback: anytype, comptime options: FunctionOptions) type {
    return struct {
        pub const kind = Kind.function;
        pub const original = callback;
        pub const calls: [1]Call = .{scalarCall(.{ .name = name }, symbol, scalar.signature(callback), options)};
    };
}

pub fn setFunction(comptime name: []const u8, comptime symbol: []const u8, comptime callback: anytype, comptime options: FunctionOptions) type {
    const S = sets.signature(callback);
    return struct {
        pub const kind = Kind.set;
        pub const original = callback;
        pub const calls: [1]Call = .{setCall(name, symbol, S, options)};
    };
}

pub fn streamFunction(comptime name: []const u8, comptime symbol: []const u8, comptime factory: anytype, comptime options: FunctionOptions) type {
    const S = streams.signature(factory);
    return struct {
        pub const kind = Kind.stream;
        pub const original = factory;
        pub const calls: [1]Call = .{setCall(name, symbol, S, options)};
    };
}

pub fn aggregate(comptime name: []const u8, comptime step_symbol: []const u8, comptime step: anytype, comptime final_symbol: []const u8, comptime final: anytype, comptime options: AggregateOptions) type {
    const S = aggregates.signature(step, final);
    identifier(name);
    if (options.initial) |initial| safeText(initial);
    const Calls: [2]Call = .{
        scalarCall(.{ .name = step_symbol }, step_symbol, S.step, options.step),
        scalarCall(.{ .name = final_symbol }, final_symbol, S.final, options.final),
    };
    if (options.step.strict and options.initial == null and
        (S.inputs.len == 0 or !S.state.sameType(S.inputs[0])))
        @compileError("pgzx.sql.ddl: STRICT aggregate without initial requires a first input matching its state type");
    if (options.initial == null) {
        if (!S.state.nullable and !options.step.strict)
            @compileError("pgzx.sql.ddl: aggregate step requires optional state or STRICT without initial");
        if (!S.final.inputs[0].nullable and !options.final.strict)
            @compileError("pgzx.sql.ddl: aggregate final requires optional state or STRICT without initial");
    }
    return struct {
        pub const kind = Kind.aggregate;
        pub const sql_name: Name = .{ .name = name };
        pub const transition = step;
        pub const finalize = final;
        pub const signature = S;
        pub const policy = options;
        pub const calls = Calls;
    };
}

pub fn parallelAggregate(comptime name: []const u8, comptime callbacks: anytype, comptime options: ParallelAggregateOptions) type {
    const S = partial.signature(callbacks);
    const managed = @hasDecl(S, "managed");
    identifier(name);
    if (managed) {
        if (options.initial != null) @compileError("pgzx.sql.ddl: internal aggregate cannot have initial");
        if (options.step.strict or options.combine.strict or options.final.strict)
            @compileError("pgzx.sql.ddl: managed step/combine/final must not be STRICT");
        if (!(options.serial orelse .{ .strict = true }).strict or !(options.deserial orelse .{ .strict = true }).strict)
            @compileError("pgzx.sql.ddl: managed serial/deserial must be STRICT");
    } else {
        if (options.serial != null or options.deserial != null)
            @compileError("pgzx.sql.ddl: serial/deserial options require managed internal state");
        if (options.initial) |initial| safeText(initial);
        if (options.initial == null) {
            if (!S.step.inputs[0].nullable and !options.step.strict)
                @compileError("pgzx.sql.ddl: parallel step requires optional state or STRICT without initial");
            if ((!S.combine.inputs[0].nullable or !S.combine.inputs[1].nullable) and !options.combine.strict)
                @compileError("pgzx.sql.ddl: parallel combine requires optional states or STRICT without initial");
            if (!S.final.inputs[0].nullable and !options.final.strict)
                @compileError("pgzx.sql.ddl: parallel final requires optional state or STRICT without initial");
        }
    }
    const Calls = [_]Call{
        scalarCall(.{ .name = callbacks.step.symbol }, callbacks.step.symbol, S.step, options.step),
        scalarCall(.{ .name = callbacks.final.symbol }, callbacks.final.symbol, S.final, options.final),
        scalarCall(.{ .name = callbacks.combine.symbol }, callbacks.combine.symbol, S.combine, options.combine),
    } ++ (if (managed) [_]Call{
        scalarCall(.{ .name = callbacks.serial.symbol }, callbacks.serial.symbol, S.serial, options.serial orelse .{ .strict = true }),
        scalarCall(.{ .name = callbacks.deserial.symbol }, callbacks.deserial.symbol, S.deserial, options.deserial orelse .{ .strict = true }),
    } else [_]Call{});
    if (!managed and options.step.strict and options.initial == null and
        (S.inputs.len == 0 or !S.state.sameType(S.inputs[0])))
        @compileError("pgzx.sql.ddl: STRICT aggregate without initial requires a first input matching its state type");
    return struct {
        pub const kind = Kind.parallel_aggregate;
        pub const sql_name: Name = .{ .name = name };
        pub const original = callbacks;
        pub const signature = S;
        pub const policy = options;
        pub const calls = Calls;
    };
}

pub fn movingAggregate(comptime name: []const u8, comptime callbacks: anytype, comptime options: MovingAggregateOptions) type {
    @setEvalBranchQuota(1000000);
    const S = moving.signature(callbacks);
    identifier(name);
    validateMovingBranch(S.plain, options.plain.initial, options.plain.step, options.plain.final);
    validateMovingBranch(S.moving, options.moving.initial, options.moving.step, options.moving.final orelse .{});
    if (options.moving.step.strict != options.moving.inverse.strict)
        @compileError("pgzx.sql.ddl: moving step and inverse must have matching STRICT policies");
    if (@hasDecl(S.moving, "managed") and options.moving.inverse.strict)
        @compileError("pgzx.sql.ddl: managed moving inverse must not be STRICT");
    if (!@hasDecl(S.moving, "final") and options.moving.final != null)
        @compileError("pgzx.sql.ddl: moving final options require a final role");
    const combine = @hasDecl(S.plain, "combine");
    const transport = combine and @hasDecl(S.plain, "managed");
    if (!combine and options.plain.combine != null)
        @compileError("pgzx.sql.ddl: combine options require a combine role");
    if (!transport and (options.plain.serial != null or options.plain.deserial != null))
        @compileError("pgzx.sql.ddl: serial/deserial options require managed parallel state");
    if (combine) {
        const policy: FunctionOptions = options.plain.combine orelse .{};
        if (transport) {
            if (policy.strict) @compileError("pgzx.sql.ddl: managed combine must not be STRICT");
            if (!(options.plain.serial orelse .{ .strict = true }).strict or !(options.plain.deserial orelse .{ .strict = true }).strict)
                @compileError("pgzx.sql.ddl: managed serial/deserial must be STRICT");
        } else if (options.plain.initial == null and !policy.strict and
            (!S.plain.combine.inputs[0].nullable or !S.plain.combine.inputs[1].nullable))
            @compileError("pgzx.sql.ddl: combine requires optional states or STRICT without initial");
    }
    const Calls = [_]Call{
        scalarCall(.{ .name = callbacks.plain.step.symbol }, callbacks.plain.step.symbol, S.plain.step, options.plain.step),
        scalarCall(.{ .name = callbacks.plain.final.symbol }, callbacks.plain.final.symbol, S.plain.final, options.plain.final),
    } ++ (if (combine) [_]Call{
        scalarCall(.{ .name = callbacks.plain.combine.symbol }, callbacks.plain.combine.symbol, S.plain.combine, options.plain.combine orelse .{}),
    } else [_]Call{}) ++ (if (transport) [_]Call{
        scalarCall(.{ .name = callbacks.plain.serial.symbol }, callbacks.plain.serial.symbol, S.plain.serial, options.plain.serial orelse .{ .strict = true }),
        scalarCall(.{ .name = callbacks.plain.deserial.symbol }, callbacks.plain.deserial.symbol, S.plain.deserial, options.plain.deserial orelse .{ .strict = true }),
    } else [_]Call{}) ++ [_]Call{
        scalarCall(.{ .name = callbacks.moving.step.symbol }, callbacks.moving.step.symbol, S.moving.step, options.moving.step),
        scalarCall(.{ .name = callbacks.moving.inverse.symbol }, callbacks.moving.inverse.symbol, S.moving.inverse, options.moving.inverse),
    } ++ (if (@hasDecl(S.moving, "final")) [_]Call{
        scalarCall(.{ .name = callbacks.moving.final.symbol }, callbacks.moving.final.symbol, S.moving.final, options.moving.final orelse .{}),
    } else [_]Call{});
    const Item = struct {
        pub const kind = Kind.moving_aggregate;
        pub const sql_name: Name = .{ .name = name };
        pub const original = callbacks;
        pub const signature = S;
        pub const policy = options;
        pub const calls = Calls;
    };
    validate(.{Item});
    return Item;
}

fn validateMovingBranch(comptime S: type, comptime initial: ?[]const u8, comptime step: FunctionOptions, comptime final: FunctionOptions) void {
    if (@hasDecl(S, "managed")) {
        if (initial != null) @compileError("pgzx.sql.ddl: internal branch cannot have initial");
        if (step.strict or final.strict) @compileError("pgzx.sql.ddl: managed step/final must not be STRICT");
        return;
    }
    if (initial) |text| {
        safeText(text);
    } else {
        if (step.strict) {
            if (S.inputs.len == 0 or !S.state.sameType(S.inputs[0]))
                @compileError("pgzx.sql.ddl: STRICT aggregate without initial requires a first input matching its state type");
        } else if (!S.state.nullable)
            @compileError("pgzx.sql.ddl: step requires optional state or STRICT without initial");
        if (@hasDecl(S, "final") and !S.final.inputs[0].nullable and !final.strict)
            @compileError("pgzx.sql.ddl: final requires optional state or STRICT without initial");
    }
}

pub fn trigger(comptime name: []const u8, comptime symbol: []const u8, comptime callback: anytype) type {
    triggers.validate(callback);
    return struct {
        pub const kind = Kind.trigger;
        pub const original = callback;
        pub const calls: [1]Call = .{checkedCall(.{ .name = .{ .name = name }, .symbol = symbol, .inputs = &.{}, .outputs = &.{}, .result_kind = .trigger })};
    };
}

/// Declare only a zero-argument function; database-wide activation is separate.
pub fn eventTrigger(comptime name: []const u8, comptime symbol: []const u8, comptime callback: anytype) type {
    event_trigger.validate(callback);
    const call = checkedCall(.{ .name = .{ .name = name }, .symbol = symbol, .inputs = &.{}, .outputs = &.{}, .result_kind = .event_trigger });
    return struct {
        pub const kind = Kind.event_trigger;
        pub const original = callback;
        pub const calls: [1]Call = .{call};
    };
}

/// Opt-in, database-wide binding. Login handlers can prevent new connections:
/// keep them brief and do not write on standbys. No privileges are inferred.
pub fn bindEventTrigger(comptime name: []const u8, comptime Handler: type, comptime options: EventTriggerOptions) type {
    identifier(name);
    if (@typeInfo(Handler) != .@"struct" or !@hasDecl(Handler, "kind") or Handler.kind != .event_trigger)
        @compileError("pgzx.sql.ddl: binding requires a ddl.eventTrigger handler");
    if (options.tags) |tags| {
        if (options.event == .login) @compileError("pgzx.sql.ddl: login event cannot have tags");
        if (tags.len == 0) @compileError("pgzx.sql.ddl: event trigger tags must not be empty");
        for (tags, 0..) |tag, i| {
            if (tag.len == 0) @compileError("pgzx.sql.ddl: event trigger tag must not be empty");
            safeText(tag);
            for (tags[0..i]) |other| {
                if (std.ascii.eqlIgnoreCase(tag, other)) @compileError("pgzx.sql.ddl: duplicate event trigger tag");
            }
        }
    }
    if (options.event == .login and pg.PG_VERSION_NUM < 170000)
        @compileError("pgzx.sql.ddl: login event requires PostgreSQL 17 or newer");
    return struct {
        pub const kind = Kind.event_binding;
        pub const binding_name = name;
        pub const handler = Handler;
        pub const policy = options;
        pub const calls: [0]Call = .{};
    };
}

/// Explicit prerequisite and known install schema. Also list the extension in
/// the control's requires. A fixed schema works on PG15–19 without search_path
/// or version-specific extension substitutions; relocation policy is manual.
pub fn requires(comptime extension: []const u8, comptime schema: []const u8) type {
    identifier(extension);
    identifier(schema);
    return struct {
        pub const kind = Kind.requires;
        pub const dependency = extension;
        pub const namespace = schema;
        pub const calls: [0]Call = .{};
    };
}

pub inline fn register(comptime items: anytype) void {
    comptime validate(items);
    inline for (items) |Item| switch (Item.kind) {
        .definition, .requires, .event_binding => {},
        .base => custom.baseType(Item.Type, Item.calls[0].symbol, Item.calls[1].symbol),
        .function => scalar.function(Item.calls[0].symbol, Item.original),
        .set => sets.setFunction(Item.calls[0].symbol, Item.original),
        .stream => streams.streamFunction(Item.calls[0].symbol, Item.original),
        .aggregate => aggregates.aggregate(Item.calls[0].symbol, Item.transition, Item.calls[1].symbol, Item.finalize),
        .parallel_aggregate => partial.aggregate(Item.original),
        .moving_aggregate => moving.aggregate(Item.original),
        .trigger => triggers.trigger(Item.calls[0].symbol, Item.original),
        .event_trigger => event_trigger.eventTrigger(Item.calls[0].symbol, Item.original),
    };
}

/// Pure comptime consumer: no exports, catalog lookups or callback execution.
/// ponytail: quadratic scans/concatenation for small declaration lists; use an
/// indexed builder only if real extension sizes exhaust the comptime budget.
pub fn render(comptime extension: []const u8, comptime items: anytype) []const u8 {
    @setEvalBranchQuota(1000000);
    comptime {
        identifier(extension);
        validate(items);
        var sql: []const u8 = localTypeGuard(items);
        for (items) |Item| {
            if (Item.kind == .definition or Item.kind == .base) {
                const id = Item.Type.identity;
                if (id.extension) |owner| {
                    if (!std.mem.eql(u8, extension, owner)) @compileError("pgzx.sql.ddl: cannot define a foreign extension type");
                }
            }
            if (Item.kind == .base) sql = sql ++ "CREATE TYPE " ++ typeName(extension, items, codec.describe(Item.Type).?) ++ ";\n";
        }
        // Every shell exists before any I/O. Complete bases before other types.
        for (items) |Item| {
            if (Item.kind != .base) continue;
            const T = Item.Type;
            for (Item.calls) |call| sql = sql ++ renderCall(extension, items, call);
            const layout = custom.storageLayout(T);
            const alignment = switch (layout.alignment) {
                .char => "char",
                .short => "int2",
                .int => "int4",
                .double => "double",
            };
            const start = "CREATE TYPE " ++ typeName(extension, items, codec.describe(T).?) ++ " (INPUT = ";
            const end = ", INTERNALLENGTH = " ++ (if (layout.length) |n| std.fmt.comptimePrint("{d}", .{n}) else "VARIABLE") ++
                ", ALIGNMENT = " ++ alignment ++ ", STORAGE = " ++ (if (layout.length != null) "plain" else "extended") ++ ")";
            sql = sql ++ renderWithCallbacks(extension, Item.calls, .{ start, ", OUTPUT = ", end });
        }
        var emitted: [items.len]bool = @splat(false);
        var remaining: usize = 0;
        for (items, 0..) |Item, i| {
            emitted[i] = Item.kind != .definition;
            if (!emitted[i]) remaining += 1;
        }
        while (remaining != 0) {
            var progress = false;
            for (items, 0..) |Item, i| {
                if (Item.kind != .definition or emitted[i]) continue;
                const T = Item.Type;
                if (@hasDecl(T, "RowType") and !ready(T, items, emitted)) continue;
                sql = sql ++ renderDefinition(extension, items, T);
                emitted[i] = true;
                remaining -= 1;
                progress = true;
            }
            if (!progress) @compileError("pgzx.sql.ddl: cyclic type dependencies");
        }
        for (items) |Item| {
            switch (Item.kind) {
                .base => continue,
                .function, .set, .stream => validateCallback(items, Item.original, Item.kind),
                .aggregate => {
                    validateCallback(items, Item.transition, .function);
                    validateCallback(items, Item.finalize, .function);
                },
                .parallel_aggregate => {
                    // Reference validation ignores opaque/injected pointers.
                    // Do not inspect deserial's private T as a SQL result.
                    const C = Item.original;
                    validateCallback(items, C.step.func, .function);
                    validateCallback(items, C.combine.func, .function);
                    validateCallback(items, C.final.func, .function);
                },
                .moving_aggregate => {
                    const C = Item.original;
                    validateCallback(items, C.plain.step.func, .function);
                    validateCallback(items, C.plain.final.func, .function);
                    if (@hasField(@TypeOf(C.plain), "combine")) validateCallback(items, C.plain.combine.func, .function);
                    validateCallback(items, C.moving.step.func, .function);
                    validateCallback(items, C.moving.inverse.func, .function);
                    if (@hasField(@TypeOf(C.moving), "final")) validateCallback(items, C.moving.final.func, .function);
                },
                else => {},
            }
            for (Item.calls) |call| sql = sql ++ renderCall(extension, items, call);
        }
        for (items) |Item| {
            if (!isAggregate(Item.kind)) continue;
            if (Item.kind == .moving_aggregate) {
                sql = sql ++ renderMovingAggregate(extension, items, Item);
                continue;
            }
            const S = Item.signature;
            const start = "CREATE AGGREGATE " ++ renderName(extension, Item.sql_name) ++ "(" ++
                (if (S.inputs.len == 0) "*" else typeList(extension, items, S.inputs)) ++ ") (SFUNC = ";
            const middle = ", STYPE = " ++ typeName(extension, items, S.state) ++ ", FINALFUNC = ";
            const end = (if (Item.policy.initial) |initial| ", INITCOND = " ++ literal(initial) else "") ++ ")";
            if (Item.kind == .aggregate) {
                sql = sql ++ renderWithCallbacks(extension, Item.calls, .{ start, middle, end });
            } else {
                const tail = (if (Item.policy.initial) |initial| ", INITCOND = " ++ literal(initial) else "") ++ ", PARALLEL = " ++ switch (Item.policy.parallel) {
                    .safe => "SAFE",
                    .restricted => "RESTRICTED",
                    .unsafe => "UNSAFE",
                } ++ ")";
                sql = sql ++ renderWithCallbacks(extension, Item.calls, if (@hasDecl(S, "managed"))
                    .{ start, middle, ", COMBINEFUNC = ", ", SERIALFUNC = ", ", DESERIALFUNC = ", tail }
                else
                    .{ start, middle, ", COMBINEFUNC = ", tail });
            }
        }
        for (items) |Item| {
            if (Item.kind != .event_binding) continue;
            var start: []const u8 = "CREATE EVENT TRIGGER " ++ quotedIdentifier(Item.binding_name) ++ " ON " ++ @tagName(Item.policy.event);
            if (Item.policy.tags) |tags| {
                start = start ++ " WHEN TAG IN (";
                for (tags, 0..) |tag, i| start = start ++ (if (i == 0) "" else ", ") ++ literal(tag);
                start = start ++ ")";
            }
            sql = sql ++ renderWithCallbacks(extension, Item.handler.calls, .{ start ++ " EXECUTE FUNCTION ", "()" });
        }
        return sql;
    }
}

fn renderMovingAggregate(comptime extension: []const u8, comptime items: anytype, comptime Item: type) []const u8 {
    const S = Item.signature;
    const p = Item.policy;
    const fragments = .{
        "CREATE AGGREGATE " ++ renderName(extension, Item.sql_name) ++ "(" ++
            (if (S.inputs.len == 0) "*" else typeList(extension, items, S.inputs)) ++ ") (SFUNC = ",
        ", STYPE = " ++ typeName(extension, items, S.plain.state) ++ ", FINALFUNC = ",
    } ++ (if (@hasDecl(S.plain, "combine")) .{", COMBINEFUNC = "} else .{}) ++
        (if (@hasDecl(S.plain, "serial")) .{ ", SERIALFUNC = ", ", DESERIALFUNC = " } else .{}) ++ .{
        ", MSFUNC = ",
        ", MINVFUNC = ",
    } ++ (if (@hasDecl(S.moving, "final")) .{", MSTYPE = " ++ typeName(extension, items, S.moving.state) ++ ", MFINALFUNC = "} else .{}) ++ .{
        (if (!@hasDecl(S.moving, "final")) ", MSTYPE = " ++ typeName(extension, items, S.moving.state) else "") ++
            (if (p.plain.initial) |initial| ", INITCOND = " ++ literal(initial) else "") ++
            (if (p.moving.initial) |initial| ", MINITCOND = " ++ literal(initial) else "") ++
            ", PARALLEL = " ++ switch (p.parallel) {
            .safe => "SAFE",
            .restricted => "RESTRICTED",
            .unsafe => "UNSAFE",
        } ++ ")",
    };
    // Ordinary aggregates default both final modification policies to READ_ONLY.
    return renderWithCallbacks(extension, Item.calls, fragments);
}

// All support functions belong to the same schema. Preserve the two-role SQL
// bytes while also qualifying every partial/transport role at installation.
fn renderWithCallbacks(comptime extension: []const u8, comptime calls: anytype, comptime fragments: anytype) []const u8 {
    var result: []const u8 = fragments[0];
    if (calls[0].name.schema != null) {
        for (calls, 0..) |call, i| result = result ++ renderName(extension, call.name) ++ fragments[i + 1];
        return result ++ ";\n";
    }
    result = literal(result);
    for (calls, 0..) |call, i| result = result ++ " || ns || " ++ literal("." ++ renderName(extension, call.name) ++ fragments[i + 1]);
    const body = "DECLARE ns pg_catalog.text := pg_catalog.quote_ident(pg_catalog.current_schema()); BEGIN EXECUTE " ++ result ++ "; END";
    return "DO LANGUAGE plpgsql " ++ literal(body) ++ ";\n";
}

// Extension-local references remain relocatable and pg_catalog keeps its normal
// precedence. Check the actual server catalog, including unsupported SQL types,
// before creating anything; a codec-only blacklist cannot make lookup safe.
fn localTypeGuard(comptime items: anytype) []const u8 {
    var names: []const u8 = "";
    for (items) |Item| {
        if ((Item.kind == .definition or Item.kind == .base) and Item.Type.identity.extension != null)
            names = names ++ (if (names.len == 0) "" else ", ") ++ literal(Item.Type.identity.name);
    }
    if (names.len == 0) return "";
    // Quote the whole body as a literal too: identifiers can contain quotes,
    // backslashes or dollar delimiters without escaping the anonymous block.
    return "DO LANGUAGE plpgsql " ++ literal("BEGIN IF EXISTS (SELECT FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace WHERE n.nspname = 'pg_catalog' AND t.typname IN (" ++ names ++
        ")) THEN RAISE EXCEPTION USING ERRCODE = '42710', MESSAGE = 'pgzx.sql.ddl: extension-local type name conflicts with pg_catalog; use an explicit schema identity'; END IF; END") ++ ";\n";
}

fn nativeType(comptime d: anytype) NativeType {
    return if (@TypeOf(d) == NativeType) d else .{ .sql = d };
}

fn nativeTypes(comptime descriptors: anytype) []const NativeType {
    const values: [descriptors.len]NativeType = blk: {
        var result: [descriptors.len]NativeType = undefined;
        for (descriptors, 0..) |d, i| result[i] = nativeType(d);
        break :blk result;
    };
    return &values;
}

fn scalarCall(comptime name: Name, comptime symbol: []const u8, comptime S: type, comptime options: FunctionOptions) Call {
    return checkedCall(.{ .name = name, .symbol = symbol, .inputs = nativeTypes(S.inputs), .outputs = nativeTypes(.{S.result}), .options = options });
}

fn setCall(comptime name: []const u8, comptime symbol: []const u8, comptime S: type, comptime options: FunctionOptions) Call {
    return checkedCall(.{
        .name = .{ .name = name },
        .symbol = symbol,
        .inputs = nativeTypes(S.inputs),
        .outputs = nativeTypes(S.outputs),
        .columns = S.column_names,
        .set = true,
        .options = options,
    });
}

fn checkedCall(comptime call: Call) Call {
    identifier(call.name.name);
    if (call.name.schema) |schema| identifier(schema);
    if (call.name.extension) |extension| identifier(extension);
    identifier(call.symbol);
    scalar.validateSymbol(call.symbol);
    for (call.inputs) |input| {
        if (input == .sql and input.sql.nullable and call.options.strict) @compileError("pgzx.sql.ddl: STRICT cannot accept optional arguments");
    }
    if (call.columns) |columns| for (columns, 0..) |column, i| {
        identifier(column);
        for (columns[0..i]) |other| {
            if (std.mem.eql(u8, column, other)) @compileError("pgzx.sql.ddl: duplicate output column");
        }
    };
    return call;
}

fn supportName(comptime id: named.Identity, comptime symbol: []const u8) Name {
    return .{ .name = symbol, .schema = id.schema, .extension = id.extension };
}

fn validate(comptime items: anytype) void {
    for (items, 0..) |Item, i| {
        if (Item.kind == .event_binding) {
            var handlers: usize = 0;
            for (items, 0..) |Other, j| {
                if (Other == Item.handler) handlers += 1;
                if (j < i and Other.kind == .event_binding and std.mem.eql(u8, Item.binding_name, Other.binding_name))
                    @compileError("pgzx.sql.ddl: duplicate event trigger binding name");
            }
            if (handlers != 1) @compileError("pgzx.sql.ddl: event trigger handler must occur exactly once in items");
        }
        if (Item.kind == .requires) for (items, 0..) |Other, j| {
            if (j < i and Other.kind == .requires and std.mem.eql(u8, Item.dependency, Other.dependency))
                @compileError("pgzx.sql.ddl: duplicate extension dependency");
        };
        if (Item.kind == .definition or Item.kind == .base) {
            const id = Item.Type.identity;
            identifier(id.name);
            identifier(id.schema orelse id.extension.?);
            for (items, 0..) |Other, j| {
                if (j >= i) continue;
                if ((Other.kind == .definition or Other.kind == .base) and id.sameType(Other.Type.identity))
                    @compileError("pgzx.sql.ddl: duplicate or conflicting type");
            }
        }
        for (Item.calls, 0..) |call, ci| {
            for (items, 0..) |Other, j| {
                for (Other.calls, 0..) |other, cj| {
                    if (j > i or (j == i and cj >= ci)) continue;
                    if (std.mem.eql(u8, call.symbol, other.symbol)) @compileError("pgzx.sql.ddl: duplicate callback symbol");
                    if (sameName(call.name, other.name) and sameInputs(call.inputs, other.inputs, items)) @compileError("pgzx.sql.ddl: duplicate SQL overload");
                }
                if (isAggregate(Other.kind) and sameName(call.name, Other.sql_name) and sameInputs(call.inputs, Other.signature.inputs, items))
                    @compileError("pgzx.sql.ddl: duplicate SQL overload");
            }
        }
        if (isAggregate(Item.kind)) for (items, 0..) |Other, j| {
            if (j >= i) continue;
            if (isAggregate(Other.kind) and sameName(Item.sql_name, Other.sql_name) and sameInputs(Item.signature.inputs, Other.signature.inputs, items))
                @compileError("pgzx.sql.ddl: duplicate SQL overload");
        };
    }
}

fn isAggregate(kind: Kind) bool {
    return kind == .aggregate or kind == .parallel_aggregate or kind == .moving_aggregate;
}

fn sameName(comptime a: Name, comptime b: Name) bool {
    // Unqualified names and current-extension names share the install schema.
    return std.mem.eql(u8, a.name, b.name) and sameText(a.schema, b.schema);
}
fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |value| if (b) |other| std.mem.eql(u8, value, other) else false else b == null;
}
fn sameInputs(comptime a: anytype, comptime b: anytype, comptime items: anytype) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        const nx = nativeType(left);
        const ny = nativeType(right);
        if (nx == .internal or ny == .internal) {
            if (nx != .internal or ny != .internal) return false;
            continue;
        }
        const x = nx.sql;
        const y = ny.sql;
        const x_oid = builtinInputOid(x, items);
        const y_oid = builtinInputOid(y, items);
        if (x_oid != null or y_oid != null) {
            if (x_oid == null or y_oid == null or x_oid.? != y_oid.?) return false;
        } else if (x.identity) |id| {
            if ((x.kind == .array) != (y.kind == .array)) return false;
            const other = y.identity.?;
            if (!id.sameType(other) and !(std.mem.eql(u8, id.name, other.name) and
                knownSchema(id, items) != null and knownSchema(other, items) != null and
                sameText(knownSchema(id, items), knownSchema(other, items)))) return false;
        } else if (x.oid != y.oid) return false;
    }
    return true;
}

fn builtinInputOid(comptime d: codec.Descriptor, comptime items: anytype) ?pg.Oid {
    const id = d.identity orelse return d.oid;
    const schema = knownSchema(id, items) orelse return null;
    if (!std.mem.eql(u8, schema, "pg_catalog")) return null;
    return codec.builtinCatalogOid(id.name, d.kind == .array);
}

fn knownSchema(comptime id: named.Identity, comptime items: anytype) ?[]const u8 {
    if (id.schema) |schema| return schema;
    for (items) |Item| {
        if (Item.kind == .requires and std.mem.eql(u8, id.extension.?, Item.dependency)) return Item.namespace;
    }
    return null;
}

fn ready(comptime T: type, comptime items: anytype, comptime emitted: [items.len]bool) bool {
    for (@typeInfo(T.RowType).@"struct".field_types) |F| {
        const d = codec.describe(F).?;
        if (d.identity) |id| for (items, 0..) |Item, i| {
            if (Item.kind == .definition and id.sameType(Item.Type.identity) and !emitted[i]) return false;
        };
    }
    return true;
}

fn renderDefinition(comptime extension: []const u8, comptime items: anytype, comptime T: type) []const u8 {
    var result: []const u8 = "CREATE TYPE " ++ typeName(extension, items, codec.describe(T).?);
    if (@hasDecl(T, "EnumType")) {
        result = result ++ " AS ENUM (";
        for (@typeInfo(T.EnumType).@"enum".field_names, 0..) |label, i| {
            result = result ++ (if (i == 0) "" else ", ") ++ literal(label);
        }
    } else {
        result = result ++ " AS (";
        const info = @typeInfo(T.RowType).@"struct";
        for (info.field_names, info.field_types, 0..) |name, F, i| {
            validateReference(items, F);
            result = result ++ (if (i == 0) "" else ", ") ++ quotedIdentifier(name) ++ " " ++ typeName(extension, items, codec.describe(F).?);
        }
    }
    return result ++ ");\n";
}

fn renderCall(comptime extension: []const u8, comptime items: anytype, comptime call: Call) []const u8 {
    var result: []const u8 = "CREATE FUNCTION " ++ renderName(extension, call.name) ++ "(" ++ typeList(extension, items, call.inputs) ++ ") RETURNS ";
    if (call.result_kind != .normal) {
        result = result ++ @tagName(call.result_kind);
    } else if (call.columns) |columns| {
        result = result ++ "TABLE (";
        for (columns, call.outputs, 0..) |column, d, i| {
            result = result ++ (if (i == 0) "" else ", ") ++ quotedIdentifier(column) ++ " " ++ typeName(extension, items, d);
        }
        result = result ++ ")";
    } else result = result ++ (if (call.set) "SETOF " else "") ++ typeName(extension, items, call.outputs[0]);
    result = result ++ " AS 'MODULE_PATHNAME', " ++ literal(call.symbol) ++ " LANGUAGE C";
    if (call.options.strict) result = result ++ " STRICT";
    if (call.options.volatility) |policy| result = result ++ " " ++ switch (policy) {
        .immutable => "IMMUTABLE",
        .stable => "STABLE",
        .@"volatile" => "VOLATILE",
    };
    if (call.options.parallel) |policy| result = result ++ " PARALLEL " ++ switch (policy) {
        .safe => "SAFE",
        .restricted => "RESTRICTED",
        .unsafe => "UNSAFE",
    };
    return result ++ ";\n";
}

fn typeList(comptime extension: []const u8, comptime items: anytype, comptime inputs: anytype) []const u8 {
    var result: []const u8 = "";
    for (inputs, 0..) |input, i| result = result ++ (if (i == 0) "" else ", ") ++ typeName(extension, items, input);
    return result;
}

fn declaration(comptime items: anytype, comptime id: named.Identity) ?type {
    for (items) |Item| {
        if ((Item.kind == .definition or Item.kind == .base) and id.sameType(Item.Type.identity)) return Item.Type;
    }
    return null;
}

// Descriptors retain SQL identity, not the Zig row, enum or codec. Compare
// those at comptime only, without invoking callbacks or codec hooks.
fn validateCallback(comptime items: anytype, comptime callback: anytype, comptime kind: Kind) void {
    const info = @typeInfo(@TypeOf(callback)).@"fn";
    for (info.param_types) |param| validateReference(items, param.?);
    const Return = info.return_type.?;
    const Output = switch (kind) {
        .set => sets.signature(callback).SinkType.Row,
        .stream => streams.signature(callback).Row,
        else => if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return,
    };
    if ((kind == .set or kind == .stream) and codec.describe(Output) == null) {
        for (@typeInfo(Output).@"struct".field_types) |F| validateReference(items, F);
    } else validateReference(items, Output);
}

fn validateReference(comptime items: anytype, comptime T: type) void {
    const d = codec.describe(T) orelse return; // injected call info or set sink
    const id = d.identity orelse return;
    const Decl = declaration(items, id) orelse return; // externally installed
    const Base = if (d.nullable) @typeInfo(T).optional.child else T;
    const Ref = if (d.kind == .array) Base.Element else Base;
    if (Ref == Decl) return;
    const kind = d.element_kind orelse d.kind;
    if (kind != codec.describe(Decl).?.kind) @compileError("pgzx.sql.ddl: type category mismatch for " ++ id.name);
    switch (kind) {
        .named_enum => {
            const labels = @typeInfo(Ref.EnumType).@"enum".field_names;
            if (labels.len != @typeInfo(Decl.EnumType).@"enum".field_names.len) @compileError("pgzx.sql.ddl: enum label mismatch for " ++ id.name);
            for (labels) |label| if (!@hasField(Decl.EnumType, label)) @compileError("pgzx.sql.ddl: enum label mismatch for " ++ id.name);
        },
        .named_composite => {
            const row = @typeInfo(Ref.RowType).@"struct";
            const expected = @typeInfo(Decl.RowType).@"struct";
            if (row.field_names.len != expected.field_names.len) @compileError("pgzx.sql.ddl: composite layout mismatch for " ++ id.name);
            for (row.field_names, expected.field_names, row.field_types, expected.field_types) |name, other, F, G| {
                const a = codec.describe(F).?;
                const b = codec.describe(G).?;
                // Overloads normalize prerequisite schemas, but a shared SQL
                // name alone doesn't make two named codecs interchangeable.
                if (!std.mem.eql(u8, name, other) or !sameInputs(&.{a}, &.{b}, items) or
                    (a.identity != null and b.identity != null and (a.element_kind orelse a.kind) != (b.element_kind orelse b.kind)))
                    @compileError("pgzx.sql.ddl: composite layout mismatch for " ++ id.name ++ "." ++ name);
                validateReference(items, F);
            }
        },
        .custom => {
            const layout = custom.storageLayout(Ref);
            const expected = custom.storageLayout(Decl);
            if (layout.length != expected.length or layout.alignment != expected.alignment)
                @compileError("pgzx.sql.ddl: base storage mismatch for " ++ id.name);
        },
        else => unreachable,
    }
}

fn typeName(comptime extension: []const u8, comptime items: anytype, comptime value: anytype) []const u8 {
    const native = nativeType(value);
    if (native == .internal) return "internal";
    const d = native.sql;
    const id = d.identity orelse return d.name;
    id.validate();
    if (id.extension) |owner| {
        if (std.mem.eql(u8, extension, owner)) {
            if (declaration(items, id) == null) @compileError("pgzx.sql.ddl: missing local type declaration");
        } else {
            for (items) |Item| {
                if (Item.kind == .requires and std.mem.eql(u8, owner, Item.dependency))
                    return quotedIdentifier(Item.namespace) ++ "." ++ quotedIdentifier(id.name) ++ (if (d.kind == .array) "[]" else "");
            }
            @compileError("pgzx.sql.ddl: foreign extension requires explicit dependency");
        }
    }
    return renderName(extension, .{ .name = id.name, .schema = id.schema, .extension = id.extension }) ++ (if (d.kind == .array) "[]" else "");
}

fn renderName(comptime extension: []const u8, comptime name: Name) []const u8 {
    if (name.schema) |schema| return quotedIdentifier(schema) ++ "." ++ quotedIdentifier(name.name);
    if (name.extension) |owner| {
        if (!std.mem.eql(u8, extension, owner)) @compileError("pgzx.sql.ddl: cannot define a foreign extension type");
    }
    return quotedIdentifier(name.name);
}

fn identifier(comptime text: []const u8) void {
    if (text.len == 0 or text.len >= @import("pgzx_pgsys").NAMEDATALEN or std.mem.findScalar(u8, text, 0) != null)
        @compileError("pgzx.sql.ddl: identifier must be nonempty, NUL-free and shorter than NAMEDATALEN");
    safeText(text);
}
fn safeText(comptime text: []const u8) void {
    if (std.mem.findScalar(u8, text, 0) != null) @compileError("pgzx.sql.ddl: SQL text must be NUL-free");
    if (std.mem.find(u8, text, "MODULE_PATHNAME") != null or std.mem.find(u8, text, "@extschema") != null or std.mem.find(u8, text, "@extowner@") != null)
        @compileError("pgzx.sql.ddl: unsafe extension substitution");
}
fn quotedIdentifier(comptime text: []const u8) []const u8 {
    identifier(text);
    var result: []const u8 = "\"";
    for (text) |ch| result = result ++ (if (ch == '"') "\"\"" else [1]u8{ch});
    return result ++ "\"";
}
fn literal(comptime text: []const u8) []const u8 {
    safeText(text);
    const backslash = std.mem.findScalar(u8, text, '\\') != null;
    var result: []const u8 = if (backslash) "E'" else "'";
    for (text) |ch| result = result ++ switch (ch) {
        '\'' => "''",
        '\\' => "\\\\",
        else => [1]u8{ch},
    };
    return result ++ "'";
}
