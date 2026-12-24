const std = @import("std");
const pg = @import("pgzx_pgsys");
const codec = @import("codec.zig");
const named = @import("named.zig");
const scalar = @import("function.zig");
const sets = @import("set.zig");
const aggregates = @import("aggregate.zig");
const custom = @import("custom.zig");
const triggers = @import("trigger.zig");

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

const Kind = enum { definition, base, function, set, aggregate, trigger, requires };
const Name = struct {
    name: []const u8,
    schema: ?[]const u8 = null,
    extension: ?[]const u8 = null,
};
const Call = struct {
    name: Name,
    symbol: []const u8,
    inputs: []const codec.Descriptor,
    outputs: []const codec.Descriptor,
    columns: ?[]const []const u8 = null,
    set: bool = false,
    trigger: bool = false,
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
        pub const calls: [1]Call = .{checkedCall(.{
            .name = .{ .name = name },
            .symbol = symbol,
            .inputs = &S.inputs,
            .outputs = &S.outputs,
            .columns = S.column_names,
            .set = true,
            .options = options,
        })};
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

pub fn trigger(comptime name: []const u8, comptime symbol: []const u8, comptime callback: anytype) type {
    triggers.validate(callback);
    return struct {
        pub const kind = Kind.trigger;
        pub const original = callback;
        pub const calls: [1]Call = .{checkedCall(.{ .name = .{ .name = name }, .symbol = symbol, .inputs = &.{}, .outputs = &.{}, .trigger = true })};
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
        .definition, .requires => {},
        .base => custom.baseType(Item.Type, Item.calls[0].symbol, Item.calls[1].symbol),
        .function => scalar.function(Item.calls[0].symbol, Item.original),
        .set => sets.setFunction(Item.calls[0].symbol, Item.original),
        .aggregate => aggregates.aggregate(Item.calls[0].symbol, Item.transition, Item.calls[1].symbol, Item.finalize),
        .trigger => triggers.trigger(Item.calls[0].symbol, Item.original),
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
            sql = sql ++ renderWithCallbacks(extension, Item.calls, start, ", OUTPUT = ", end);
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
                .function, .set => validateCallback(items, Item.original, Item.kind == .set),
                .aggregate => {
                    validateCallback(items, Item.transition, false);
                    validateCallback(items, Item.finalize, false);
                },
                else => {},
            }
            for (Item.calls) |call| sql = sql ++ renderCall(extension, items, call);
        }
        for (items) |Item| {
            if (Item.kind != .aggregate) continue;
            const S = Item.signature;
            const start = "CREATE AGGREGATE " ++ renderName(extension, Item.sql_name) ++ "(" ++
                (if (S.inputs.len == 0) "*" else typeList(extension, items, S.inputs)) ++ ") (SFUNC = ";
            const middle = ", STYPE = " ++ typeName(extension, items, S.state) ++ ", FINALFUNC = ";
            const end = (if (Item.policy.initial) |initial| ", INITCOND = " ++ literal(initial) else "") ++ ")";
            sql = sql ++ renderWithCallbacks(extension, Item.calls, start, middle, end);
        }
        return sql;
    }
}

// Both support functions belong to the same schema. For relocatable types and
// aggregates, qualify them at install time so pg_catalog cannot win lookup.
fn renderWithCallbacks(
    comptime extension: []const u8,
    comptime calls: [2]Call,
    comptime start: []const u8,
    comptime middle: []const u8,
    comptime end: []const u8,
) []const u8 {
    const first = renderName(extension, calls[0].name);
    const second = renderName(extension, calls[1].name);
    if (calls[0].name.schema != null) return start ++ first ++ middle ++ second ++ end ++ ";\n";
    const body = "DECLARE ns pg_catalog.text := pg_catalog.quote_ident(pg_catalog.current_schema()); BEGIN EXECUTE " ++
        literal(start) ++ " || ns || " ++ literal("." ++ first ++ middle) ++ " || ns || " ++ literal("." ++ second ++ end) ++ "; END";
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

fn scalarCall(comptime name: Name, comptime symbol: []const u8, comptime S: type, comptime options: FunctionOptions) Call {
    return checkedCall(.{ .name = name, .symbol = symbol, .inputs = &S.inputs, .outputs = &.{S.result}, .options = options });
}

fn checkedCall(comptime call: Call) Call {
    identifier(call.name.name);
    if (call.name.schema) |schema| identifier(schema);
    if (call.name.extension) |extension| identifier(extension);
    identifier(call.symbol);
    if (std.mem.startsWith(u8, call.symbol, "pg_finfo_") or std.mem.eql(u8, call.symbol, "Pg_magic_func") or
        std.mem.startsWith(u8, call.symbol, "_PG_")) @compileError("pgzx.sql.ddl: reserved callback symbol");
    for (call.symbol, 0..) |ch, i| {
        if (!(std.ascii.isAlphabetic(ch) or ch == '_' or (i != 0 and std.ascii.isDigit(ch))))
            @compileError("pgzx.sql.ddl: callback symbol must be a C identifier");
    }
    for (call.inputs) |input| {
        if (input.nullable and call.options.strict) @compileError("pgzx.sql.ddl: STRICT cannot accept optional arguments");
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
                if (Other.kind == .aggregate and sameName(call.name, Other.sql_name) and sameInputs(call.inputs, Other.signature.inputs, items))
                    @compileError("pgzx.sql.ddl: duplicate SQL overload");
            }
        }
        if (Item.kind == .aggregate) for (items, 0..) |Other, j| {
            if (j >= i) continue;
            if (Other.kind == .aggregate and sameName(Item.sql_name, Other.sql_name) and sameInputs(Item.signature.inputs, Other.signature.inputs, items))
                @compileError("pgzx.sql.ddl: duplicate SQL overload");
        };
    }
}

fn sameName(comptime a: Name, comptime b: Name) bool {
    // Unqualified names and current-extension names share the install schema.
    return std.mem.eql(u8, a.name, b.name) and sameText(a.schema, b.schema);
}
fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |value| if (b) |other| std.mem.eql(u8, value, other) else false else b == null;
}
fn sameInputs(comptime a: []const codec.Descriptor, comptime b: []const codec.Descriptor, comptime items: anytype) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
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
    if (call.trigger) {
        result = result ++ "trigger";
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

fn typeList(comptime extension: []const u8, comptime items: anytype, comptime inputs: []const codec.Descriptor) []const u8 {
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
fn validateCallback(comptime items: anytype, comptime callback: anytype, comptime is_set: bool) void {
    const info = @typeInfo(@TypeOf(callback)).@"fn";
    for (info.param_types) |param| validateReference(items, param.?);
    const Return = info.return_type.?;
    const Output = if (is_set) sets.signature(callback).SinkType.Row else if (@typeInfo(Return) == .error_union) @typeInfo(Return).error_union.payload else Return;
    if (is_set and codec.describe(Output) == null) {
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

fn typeName(comptime extension: []const u8, comptime items: anytype, comptime d: codec.Descriptor) []const u8 {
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
