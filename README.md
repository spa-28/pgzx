<div align="center">
  <img src="brand-kit/banner/pgzx-banner-github@2x.png" alt="pgzx logo" />
</div>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-green" alt="License - Apache 2.0"></a>&nbsp;
  <a href="https://github.com/spa-28/pgzx/actions/workflows/check.yaml?query=branch%3Amain"><img src="https://github.com/spa-28/pgzx/actions/workflows/check.yaml/badge.svg?branch=main" alt="CI Build"></a> &nbsp;
  <a href="CHANGELOG.md">Changelog</a>
</p>


# pgzx - Create Postgres Extensions with Zig!

`pgzx` is a library for developing PostgreSQL extensions written in Zig. It provides a set of utilities (e.g. error handling, memory allocators, wrappers) as well as a development environment that simplifies integrating with the Postgres code base.

[spa-28/pgzx](https://github.com/spa-28/pgzx) is an independently maintained fork of [xataio/pgzx](https://github.com/xataio/pgzx). This README has been modified for the fork. Releases from this repository are not upstream Xata releases.

## Why Zig?

[Zig](https://ziglang.org/) is a small and simple language that aims to be a "modern C" and make system-level code bases easier to maintain. It provides safe memory management, compilation time code execution (comptime), and a rich standard library.

Zig can interact with C code quite naturally: it supports the C ABI, can work with C pointers and types directly, it can import header files and even translate C code to Zig code. Thanks to this interoperability, a Postgres extension written in Zig can, theoretically, accomplish anything that a C extension can. This means you get full power AND a modern language and standard library to write your extension.

While in theory you can write any extension in Zig that you could in C, in practice you will need to make sense of a lot of Postgres internals in order to know how to correctly use them from Zig. Also, Postgres makes extensive use of macros, and not all of them can be translated automatically. This is where pgzx comes in: it provides a set of Zig modules that make the development of Postgres Extensions in Zig much simpler.

## Examples

The following sample extensions (ordered from simple to complex) show how to use pgzx:

| Extension                                  | Description |
|--------------------------------------------|-------------|
| [char_count_zig](examples/char_count_zig/) | Adds a function that counts how many times a particular character shows up in a string. Shows how to register a function and how to interpret the parameters. |
| [pghostname_zig](examples/pghostname_zig/) | Adds a function that returns the database server's host name. |
| [pgaudit_zig](examples/pgaudit_zig/)       | Inspired by the pgaudit C extension, this one registers callbacks to multiple hooks and uses more advanced error handling and memory allocation patterns. |

## Docs


The [checked-in API reference](docs/) was generated with Zig 0.17.1 and PostgreSQL 19 headers. It is a PG19 reference snapshot, while the default Nix development shell is PG18. Native bindings follow the selected server headers, so declarations can differ by PostgreSQL major version. The [Xata upstream site](https://xataio.github.io/pgzx/) is maintained separately.

To browse the current source, run `zig build serve_docs` in the development shell and open [the local API reference](http://127.0.0.1:8080/#docs). Use the `pg19` shell for PostgreSQL 19 bindings. `zig build docs` writes to `zig-out/share/pgzx/docs` without changing the checked-in snapshot.

Start with [a new extension](#getting-started), [migrate an existing extension](#migration-guide), or [choose an SPI plan or cursor](#choosing-an-spi-plan-or-cursor). For supported versions, see [Status/Roadmap](#statusroadmap).

### Getting Started

Use **Zig 0.17.1** and the development headers and `pg_config` for the PostgreSQL major version that will load the extension (15–19).

#### Add pgzx to a Zig project

Use a [published Git tag](https://github.com/spa-28/pgzx/tags) from this fork. The examples below use `v0.4.0` and require that tag to exist. For an unreleased checkout, use the [local dependency instructions](nix/templates/init/README.md#using-a-local-pgzx-checkout) instead.

If `build.zig.zon` already contains a `.pgzx` dependency, remove that entry first. In particular, Zig 0.17.1 can replace the starter's URL without adding the missing hash. From your project root, run:

```sh
zig fetch --save 'git+https://github.com/spa-28/pgzx.git#v0.4.0'
zig build --fetch
```

Zig resolves the tag to a commit and saves the URL and package hash in `build.zig.zon`. Commit that file, not `zig-pkg/` or `.zig-cache/`. See the [starter build script](nix/templates/init/build.zig) for how to import `pgzx` and build an extension. No separate release archive or manual hash calculation is needed.

#### Start a new extension with Nix

The [Nix flake](https://nixos.wiki/wiki/Flakes) provides a development shell and a starter extension that exports `hello()`:

```sh
mkdir my_extension
cd my_extension
nix flake init -t github:spa-28/pgzx/v0.4.0
```

The template defaults to `main`. For a release, set the `pgzx` input URL in the generated `flake.nix` to `github:spa-28/pgzx/v0.4.0`, enter `nix develop`, then replace the starter's `.pgzx` dependency [as above](#add-pgzx-to-a-zig-project). Run `./test.sh` to test against a disposable database. See the [starter README](nix/templates/init/README.md) for development with a local checkout or `main`.

The development shell declares a few environment variables used by the project (see [devshell.nix](./devshell.nix)):
- `PRJ_ROOT`: folder of the current project. If not set some shell scripts will
  ask `git` to find the projects folder. Some scripts use this environment variable to ensure that you can run the script from within any folder within your project.
- `PG_HOME`: Installation path of your postgres instance. When building postgres from scratch this matches the 
path prefix used by `make install`. When using the development shell we will relocate/build the postgres extension into the `./out` folder and create a symlink `./out/default` to the local version. If you plan to build and install the extension with another PostgreSQL installation set `PG_HOME=$(dirname $(pg_config --bindir))`.


Next we want to rename the project to match our extension name. To do so, update the file names in the `extension` folder, and replace `my_extension` with your project name in the `README.md`, `build.zig`, `build.zig.zon`, and extensions SQL file.

### Migration guide

If you are upgrading from `v0.3.0` or the Zig 0.16 development branch, rebuild each extension with **Zig 0.17.1** against the headers of the PostgreSQL major version that will load it (15–19). The [starter instructions](nix/templates/init/README.md) explain how to keep the Zig dependency and Nix input on the same revision. The PG19 reference does not change the default PG18 shell.

Starting with `0.4.0`, this fork has its own Zig package fingerprint. [Refresh the dependency](#add-pgzx-to-a-zig-project) rather than reusing the old hash. Keep the Nix input and Zig dependency on the same revision.

#### Move queries onto the SPI session

`spi.connect()` and `spi.connectNonAtomic()` now return a `Session` instead of `void`. Replace `try spi.connect()` with `const s = try spi.connect()` and call `s.query`, `s.queryTyped` or `s.convProcessed` instead of the corresponding free functions. `spi.exec` and `spi.finish` remain module functions. If you only need `exec`, explicitly discard the session with `_ = try spi.connect()`.

```zig
fn answer() !i32 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.queryTyped(i32, "SELECT 42::integer", .{});
    defer rows.deinit();
    return (try rows.next()) orelse error.NoRows;
}
```

Use `rows.get(T, column)` instead of calling `spi.convBinValue` directly. Advance the iterator first and use one-based columns. Release the result before finishing its session. See [SPI queries and ownership](#spi-queries-and-ownership) for borrowed values, copies and SQL NULL.

#### Check statement text and server-specific code

- An embedded NUL in SQL text no longer silently truncates a statement. SPI returns `error.InvalidSqlText`; the libpq client (`pgzx.pq.Conn.exec`, `execParams`, `sendQuery` and `sendQueryParams`) returns `error.SendFailed`. Check both error sets if you wrap both APIs. Send binary data as a parameter, not as part of the SQL text.
- System locks are generated from the selected server headers. Guard version-specific names with `@hasDecl`; `ShmemIndex` is absent on PG19. On PG15–18, use `try options.getSharedSize()` for a fixed hash directory. On PG19 omit `segment_size` and `dir`. For a full default-layout reservation on any supported version, see [shared hash sizing](#statusroadmap).

#### If you used the development SQL API

These changes concern early adopters of `pgzx.sql`, not extensions that only use the raw FMGR interface.

- High-level callback symbols must be C identifiers. Rename exports using `Pg_magic_func`, `_PG_*` or `pg_finfo_*` and update any handwritten `AS` clauses. Keep real module initialization hooks separate from SQL callbacks.
- If you inspect `Item.calls` on a declaration returned by `sql.ddl`, replace `call.trigger` with `call.result_kind == .trigger`. Handle `.event_trigger` separately from `.normal` and `.trigger`. Trigger functions have no ordinary output descriptors.
- `call.inputs` and `call.outputs` now contain tagged `NativeType` values, not bare descriptors. Check `input == .sql` before reading `input.sql.nullable`, for example. The `.internal` case represents PostgreSQL-managed aggregate state, not a scalar value. Code that only uses `ddl.register` and `ddl.render` does not need to unpack these fields.

### Logging and error handling

Postgres [error reporting functions](https://www.postgresql.org/docs/current/error-message-reporting.html) are used to report errors and log messages. They have typical logging functionality like log levels and formatting, but also Postgres specific functionality, like error reports that can be thrown and caught like exceptions. `pgzx` provides a wrapper around these functions that makes it easier to use from Zig.

Simple logging can be done with functions like [Log][docs_Log], [Info][docs_Info], [Notice][docs_Notice], [Warning][docs_Warning], for example:

```zig
    elog.Info(@src(), "input_text: {s}\n", .{input_text});
```

Note the `@src()` built-in which provides the file location. This will be stored in the error report.

To report errors during execution, use the [Error][docs_Error] or [ErrorThrow][docs_ErrorThrow] functions. The latter will throw an error report, which can be caught by the Postgres error handling system (explained below). Example with `Error`:

```zig
    if (target_char.len > 1) {
        return elog.Error(@src(), "Target char is more than one byte", .{});
    }
```

The elog module also exports functions that resemble the C API including functions like `ereport`, `errcode`, or `errmsg`.

Use `pgzx.elog.supports_soft_errors` before constructing an `ErrorSaveContext` (available on PostgreSQL 16 and later). On PostgreSQL 15, `errsave` raises an ordinary `ERROR`, and `errsaveNoJump` returns `error.PGErrorStack`; neither saves a soft error.

If you browse through the Postgres source code, you'll see the [PG_TRY / PG_CATCH / PG_FINALLY](https://github.com/postgres/postgres/blob/master/src/include/utils/elog.h#L318) macros used as a form of "exception handling" in C, catching errors raised by the [ereport](https://www.postgresql.org/docs/current/error-message-reporting.html) family of functions. These macros make use of long jumps (i.e. jumps across function boundaries) to the "catch/finally" destination. This means we need to be careful when calling Postgres functions from Zig. For example, if the called C function raises an `ereport` error, the long jump might skip the Zig code that would have cleaned up resources (e.g. `errdefer`).

pgzx offers an alternative Zig implementation for the PG_TRY family of macros. This typically looks in code something like this:

```zig
    var errctx = pgzx.err.Context.init();
    defer errctx.deinit();
    if (errctx.pg_try()) {
        // zig code that calls several Postgres C functions.
    } else {
        return errctx.errorValue();
    }
```

The above code pattern makes sure that we catch any errors raised by Postgres functions and return them as Zig errors. This way, we make sure that all the `defer` and `errdefer` code in the caller(s) are executed as expected. For more details, see the documentation for the [pgzx.err.Context][docs_Context] struct.

The above code pattern is implemented in a [wrap][docs_wrap] convenience function which takes a function and its arguments, and executes it in a block like the above. For example:

```zig
    try pgzx.err.wrap(myFunction, .{arg1, arg2});
```

### Memory context allocators

Postgres uses a [memory context system](https://github.com/postgres/postgres/blob/master/src/backend/utils/mmgr/README) to manage memory. Memory allocated in a context can be freed all at once (for example, when a query execution is finished), which simplifies memory management significantly, because you only need to track contexts, not individual allocations. Contexts are also hierarchical, so you can create a context that is a child of another context, and when the parent context is freed, all children are freed as well.

Prefer a [context-bound allocator][docs_MemoryContextAllocator] for buffers and collections that may grow while another PostgreSQL context is active. Create a child context with [createAllocSetContext][docs_createAllocSetContext] and pass the same allocator to every operation on the collection:

```zig
    var memctx = try pgzx.mem.createAllocSetContext("zig_context", .{ .parent = pg.CurrentMemoryContext });
    defer memctx.deinit();
    const allocator = memctx.allocator();

    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    try buffer.appendSlice(allocator, "payload");
```

Growth stays in `memctx` even if a different context is current. Choose a parent that lives as long as the buffer, and keep `memctx` in place until the collection is done with its allocator. To allocate in an existing context instead, use `MemoryContextAllocator.init(context, .{})`; don't call `deinit` on that wrapper unless you own the context.

With the default allocation flags, alignment above PostgreSQL's `MAXIMUM_ALIGNOF` requires both headers and a running server from PostgreSQL 16.15+, 17.11+, 18.5+, or a final PostgreSQL 19 release. On older releases and PostgreSQL 19 prereleases, those requests return Zig's `error.OutOfMemory` without raising a PostgreSQL error. Starting with PostgreSQL 16, a memory context allocator created with `.flags = 0` can request higher alignment on these builds, but allocation failure may raise PostgreSQL `ERROR` instead. PostgreSQL 15 has no native over-aligned allocation API. pgzx aligns its own stream and aggregate state inside context-owned storage, so a state containing `i128` works on all supported versions. This does not change the limits on allocations made by callbacks.

Slab contexts require allocations of exactly `chunk_size` bytes. pgzx rejects alignment above `MAXIMUM_ALIGNOF` on slabs regardless of flags or PostgreSQL version, because PostgreSQL would add padding to the requested size. Use an AllocSet for over-aligned or growable buffers.

Use `PGCurrentContextAllocator` for scratch data scoped to the current context. Call its `remap` directly to grow an existing buffer in its original context or get `null` with the old buffer intact. In contrast, Zig's `realloc` may retry a failed remap by allocating in the current context.

For PostgreSQL's native behavior, call `pgzx.pg.repalloc` explicitly on a live PostgreSQL allocation. Use the returned pointer: the address can change, but the owning context does not. Unlike direct `remap`, native `repalloc` raises PostgreSQL `ERROR` on allocation failure.

It's also possible to register a callback for when the memory context is destroyed or reset. This is useful to free or close resources that are tied to the context (e.g. sockets). pgzx provides an utility to register a callback:

```zig
    try memctx.registerAllocResetCallback(
        queryDesc.*.estate.*.es_query_cxt,
        pgaudit_zig_MemoryContextCallback,
    );
```

### Function manager

For raw ABI control, use `PG_FUNCTION_INFO_V1` with a C-ABI callback taking `pgzx.pg.FunctionCallInfo` and returning `pgzx.pg.Datum`. Existing [PG_FUNCTION_V1][docs_PG_FUNCTION_V1] and `PG_EXPORT` registrations retain their legacy converters; they do not opt into the typed SQL contract.

For checked scalar arguments and results, register explicitly with `pgzx.sql.function`:

```zig
comptime {
    pgzx.sql.function("my_function", myFunction);
}

fn myFunction(value: ?i32) ?i32 {
    return value;
}
```

The scalar mappings include PostgreSQL `integer` (`int4`) to `i32`, `text` to `[]const u8`, `bytea` to `sql.Bytea`, and `uuid` to `sql.Uuid`. The other public wrappers are `sql.Oid`, `sql.Char`, `sql.Name`, `sql.CString`, `sql.Array(T)`, `sql.Jsonb`, `sql.Numeric`, `sql.Date`, `sql.Time`, `sql.Timestamp`, `sql.TimestampTz`, `sql.Interval`, `sql.Inet`, `sql.Cidr`, and the `sql.Address` network helper. Do not substitute unsigned integers, raw `pg.Datum`, or sentinel-slice aliases for the named wrappers.

`?T` represents SQL NULL, but it does not bypass type checking: pgzx resolves the expected OID before inspecting NULL or data. It accepts a domain only when its base type is exactly `T`; a mismatched typed NULL is rejected, and a NULL for non-optional `T` returns `error.UnexpectedNullValue`. To migrate a legacy registration, replace its `PG_FUNCTION_V1` call with `sql.function` and keep its handwritten `CREATE FUNCTION` declaration aligned with the callback. Optional arguments require `CALLED ON NULL INPUT`, not `STRICT`. `sql.signature` remains metadata only; leave low-level ABI callbacks on the raw path.

High-level SQL registrations require C identifier symbols. `Pg_magic_func` and names starting with `_PG_` or `pg_finfo_` are reserved for PostgreSQL, not SQL callbacks. This applies to both direct registration and generated DDL.

#### Native values and arrays

Use `const sql = pgzx.sql;` in the following examples. `sql.Jsonb` and `sql.Numeric` retain PostgreSQL values, not JSON strings or Zig floats. These native values support `try T.parse(bytes)` and `try value.toText()` using PostgreSQL input/output rules. Text output follows server `DateStyle`, `TimeZone`, and `IntervalStyle` settings where applicable.

| Zig | SQL | Representation |
| --- | --- | --- |
| `sql.Jsonb` | `jsonb` | Native JSONB; `try sql.Jsonb.parse("null")` is not SQL NULL |
| `sql.Numeric` | `numeric` | Exact decimal, including scale and special values |
| `sql.Date` | `date` | Days since 2000-01-01 |
| `sql.Time` | `time` | Microseconds since midnight |
| `sql.Timestamp` | `timestamp` | Microseconds since 2000-01-01 without time zone |
| `sql.TimestampTz` | `timestamptz` | Microseconds since 2000-01-01 UTC |
| `sql.Interval` | `interval` | Separate `months: i32`, `days: i32`, and `microseconds: i64`; no normalization |
| `sql.Inet` | `inet` | `address: sql.Address` and `prefix: u8` |
| `sql.Cidr` | `cidr` | `address: sql.Address` and `prefix: u8` |

`sql.Address` is either `.v4: [4]u8` or `.v6: [16]u8`. Prefixes are `0..32` for IPv4 and `0..128` for IPv6. `Inet` preserves host bits; `Cidr` rejects host bits after its prefix. On PostgreSQL 17 and later, `Interval.parse`/`toText` also round-trip `-infinity` and `infinity`.

`sql.Array(T)` is **one SQL column**. Pass a non-optional element type, not a nested array type. For example, this represents the PostgreSQL `integer[]` value `[0:1][-2:-1]={{1,NULL},{3,4}}`:

```zig
const grid = try sql.Array(i32).init(&.{ 2, 2 }, &.{ 0, -2 }, &.{ 1, null, 3, 4 });
```

`dimensions` and `lower_bounds` describe the shape. `elements` is a flat, row-major slice of `?T` values. Zero dimensions with no elements represents an empty array; use `?sql.Array(i32)` for a nullable array. Keep the slices passed to `init` alive while using the array. To return an array built from local buffers, call `try grid.copy()` before leaving their scope. The copy belongs to the current PostgreSQL memory context, which must outlive the caller's use of the copy. The same context rule applies to `Jsonb.copy()` and `Numeric.copy()`.

#### Named values, composites, and custom codecs

`sql.Identity` requires exactly one qualifier: `.schema` resolves that exact schema, while `.extension` resolves the extension's current schema and verifies its object membership. Neither uses `search_path`, and an extension-qualified type keeps resolving after `ALTER EXTENSION ... SET SCHEMA`. Identifiers are nonempty, NUL-free, and shorter than `NAMEDATALEN`. Named wrappers retain no static catalog OID: every use resolves and validates the current identity. A dropped/recreated type or changed extension membership makes an existing prepared plan fail with `error.SqlTypeMismatch`; close and prepare it again.

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;
const ddl = sql.ddl;

const Mood = pgzx.sql.Enum(.{ .extension = "demo", .name = "mood" }, enum { sad, ok });
fn echoMood(x: Mood) Mood {
    return x;
}

pub const items = .{
    ddl.function("echo_mood", "demo_echo_mood", echoMood, .{}),
    ddl.define(Mood),
};
```

`sql.Enum(identity, E)` requires an exhaustive Zig enum. PostgreSQL labels must match the Zig field names; neither tag values nor declaration order are converted by ordinal. `sql.Composite(identity, Row)` requires a named, non-tuple struct; its field names, order, and SQL type OIDs must match the catalog definition. Both named values, including `sql.Array(Named)`, are validated against their exact catalog identity. A borrowed composite includes row-scoped borrowed fields; call `try value.copy()` while that row is live to retain it.

`sql.Custom(identity, Codec)` wraps an installed base type. Its codec needs `Value`, `storage: sql.StorageLayout`, `encode(value: Value) ![]const u8`, and `decode(bytes: []const u8) !Value`. `parse(text: []const u8) !Value` and `format(value: Value) ![:0]const u8` are additionally required only when `sql.baseType` or `ddl.base` supplies input/output functions for a new base type.

`storage.length` is the payload size excluding a varlena header: it is a fixed length from 1 through 32767 or `null` for variable storage. Variable storage permits only `.int` or `.double` alignment. Any hook-returned storage that a value or output references must be valid in `CurrentMemoryContext`, never a temporary local frame. `Custom.copy()` promotes its payload to that context; do this while a borrowed value is live, since returning a borrowed custom value fails with `error.BorrowedResult`. Use `sql.baseType` with handwritten SQL, or `ddl.base` below for generated input/output declarations.

#### Opt-in generated extension SQL

Handwritten control files, install directories, and SQL remain the default. Keep the normal library/control installation and add generation as a separate step for a declarations module exporting `pub const items`:

```zig
b.getInstallStep().dependOn(&project.installExtensionDir().step);
b.getInstallStep().dependOn(&project.installExtensionLib().step);
const gen = project.installExtensionSql(b.path("src/declarations.zig"));
b.step("sql", "Generate extension SQL").dependOn(gen);
```

`zig build -p "$PG_HOME"` installs the library and control files. Run `zig build sql -p "$PG_HOME"` separately to install the generated script. For the [relocatable demo](ci/ddl/build.zig), project version `1.0` produces `demo--1.0.sql`. Its handwritten [demo.control](ci/ddl/extension/demo.control) is:

```ini
default_version = '1.0'
relocatable = true
requires = 'plpgsql'
module_pathname = '$libdir/demo'
```

Register the same declarations from the backend root with `comptime { sql.ddl.register(@import("declarations.zig").items); }`. The [external fixture declarations](ci/ddl/src/declarations.zig), [generated-install checks](ci/ddl/check.sql), and [consumer test](ci/test-ddl.sh) are executable examples. Generation refuses a manual source script with its generated filename; at the destination it accepts only identical regular-file bytes and refuses a differing file, directory, or symlink.

Use `ddl.define`, `ddl.base`, `ddl.function`, `ddl.setFunction`, `ddl.streamFunction`, `ddl.aggregate`, `ddl.parallelAggregate`, `ddl.movingAggregate`, `ddl.trigger`, `ddl.eventTrigger`, `ddl.bindEventTrigger`, and `ddl.requires` in `items`. `define` and `base` allow `.schema` identities for exact-schema objects or this extension's `.extension` identities for relocatable owned names; a foreign extension-owned definition is rejected. For a foreign type, use `ddl.requires("foreign", "fixed_schema")` and also list `foreign` in the control file's `requires`: rendered names use that fixed schema, never `search_path` or extension substitutions, and its relocation policy remains manual. The declarations module is compiled into a target object with the extension's selected target and optimization metadata; pgzx extracts its SQL bytes and rejects metadata disagreement before installation. It does not execute callbacks or import the backend root to generate SQL.

Generation deliberately leaves policy handwritten: keep the control file, grants, postscript, and ordinary data-trigger targets in your extension source. `ddl.bindEventTrigger` is the explicit generated alternative for a database-wide event binding described below. Require `plpgsql` in the control file when generating extension-local types or aggregates. A `DO` block rejects local type names that collide with `pg_catalog`. Generated aggregates qualify both support functions with the actual installation schema, even when a built-in has the same signature. Generation rejects duplicate callback symbols and SQL overloads. A named reference, including an array element, must match the declared type's category and SQL representation: enum labels, ordered composite field names and types, or base storage length and alignment. The Zig types need not be identical. `STRICT` aggregate steps require either an explicit `initial` value or a first input with the state type; optional inputs cannot be `STRICT`. `ddl.base` generates `STRICT` input and output functions, but does not infer volatility: PostgreSQL may warn about the omitted volatility, and callers must not treat those functions as immutable.

#### Sets, aggregates and triggers

Use separate registrations for server callbacks. As with `sql.function`, declare the SQL objects in your extension script. For example:

```zig
fn series(out: *sql.SetOf(i32), n: i32) !void {
    var i: i32 = 0;
    while (i < n) : (i += 1) try out.put(i);
}

fn smallest(state: ?i32, x: ?i32) ?i32 {
    const n = x orelse return state;
    return @min(state orelse n, n);
}

fn result(state: ?i32) ?i32 {
    return state;
}

fn checkQuantity(t: *sql.Trigger) !sql.TriggerAction {
    if (try t.new(?i32, 1)) |n| {
        if (n < 0) return .skip;
    } else {
        try t.setNew(1, @as(i32, 0));
    }
    return .proceed;
}

comptime {
    sql.setFunction("series", series);
    sql.aggregate("smallest_step", smallest, "smallest_final", result);
    sql.trigger("check_quantity", checkQuantity);
}
```

```sql
CREATE FUNCTION series(integer) RETURNS SETOF integer
    AS 'MODULE_PATHNAME', 'series' LANGUAGE C STRICT;
CREATE FUNCTION smallest_step(integer, integer) RETURNS integer
    AS 'MODULE_PATHNAME', 'smallest_step' LANGUAGE C;
CREATE FUNCTION smallest_final(integer) RETURNS integer
    AS 'MODULE_PATHNAME', 'smallest_final' LANGUAGE C;
CREATE AGGREGATE smallest(integer) (
    SFUNC = smallest_step, STYPE = integer, FINALFUNC = smallest_final
);
CREATE FUNCTION check_quantity() RETURNS trigger
    AS 'MODULE_PATHNAME', 'check_quantity' LANGUAGE C;
CREATE TABLE stock (quantity integer);
CREATE TRIGGER check_quantity BEFORE INSERT OR UPDATE ON stock
    FOR EACH ROW EXECUTE FUNCTION check_quantity();
```

* `series(3)` emits `0`, `1`, `2`. PostgreSQL materializes the set; the sink is not an SQL parameter. For `RETURNS TABLE`, pass a named struct to `sql.SetOf` and match its fields to SQL columns **by position**. `put` copies each row. Output columns with domains or type modifiers such as `numeric(3,0)` are rejected, even for an empty set.
* A materialized `SETOF` named composite has a NULL flag for each attribute, not for the tuple itself. Passing a whole SQL NULL to `put` for an expanded composite returns `error.UnexpectedNullValue` (`22004`). A present tuple with all fields NULL is valid. Use a [streaming SRF](#streaming-set-returning-functions) to preserve whole-composite NULLs in a target list. Changes to the result type during a callback are checked before the set is returned.
* `smallest` ignores NULLs and returns NULL for empty or all-NULL input. PostgreSQL owns each group's state. Use an ordinary SQL type, not `internal`. The support functions are for ordinary aggregation, not direct calls, window execution or parallel combination. Without `INITCOND`, `sql.ddl.aggregate` requires each non-`STRICT` support function to accept an optional state: the first transition and the final call for an empty group can receive NULL.
* `check_quantity` skips negative quantities and replaces NULL with zero. `old` and `new` read one-based columns when the corresponding row exists. Only `BEFORE ROW INSERT/UPDATE` can call `setNew`; it rejects generated columns, domains and type modifiers. Check `t.event`, `t.timing` and `t.level` when sharing callbacks. Statement triggers have no individual `OLD`/`NEW` row. PostgreSQL ignores the action for `AFTER` and statement triggers.

Stored generated columns are readable in `OLD` and in `AFTER` triggers' `NEW` rows. Reading them in `BEFORE NEW`, or reading a virtual generated column in either row, returns `error.SqlTriggerOperation` even for `?T`: an unavailable value is not SQL NULL.

#### Transition tables

A data-change callback can read a named `REFERENCING` transition store through `sql.Trigger`. `oldTableName()` and `newTableName()` expose optional borrowed raw aliases, not SQL text; `connectTransitions()` quotes those identifiers before reading them. On an ordinary table, the store is available only for non-constraint `AFTER` row or statement triggers: `INSERT` permits `NEW TABLE`, `DELETE` permits `OLD TABLE`, and `UPDATE` permits either or both. `BEFORE`, `INSTEAD OF`, and `TRUNCATE` triggers cannot use it; neither can `UPDATE OF` nor a multi-event trigger. A partitioned table may use transition tables only with `AFTER ... FOR EACH STATEMENT`, not `FOR EACH ROW`. An omitted `REFERENCING` clause or unavailable side is absent, not an empty table: `connectTransitions()` or the matching `oldRows`/`newRows` call rejects it. A named store can instead be present and empty.

The following direct-registration example is runnable in a disposable database after installing `my_extension` at `$libdir/my_extension`. It binds the callback explicitly in SQL, sums the whole inserted statement, and writes a verifiable receipt to a temporary table.

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

fn auditBatch(t: *sql.Trigger) !sql.TriggerAction {
    const tables = try t.connectTransitions();
    defer pgzx.spi.finish();
    var sum: i64 = 0;
    {
        var rows = try tables.newRows(struct { id: i32, amount: ?i32 });
        defer rows.deinit();
        while (try rows.next()) |row| sum += row.amount orelse 0;
    }

    const Log = struct { total: i64 };
    var log = try tables.session.prepare(Log, "INSERT INTO pg_temp.audit_batch_log VALUES ($1)");
    errdefer log.close() catch {};
    _ = try log.exec(.{ .total = sum }, .{});
    try log.close();
    return .proceed;
}

comptime {
    pgzx.PG_MODULE_MAGIC();
    sql.trigger("audit_batch", auditBatch);
}
```

```sql
BEGIN;
CREATE TEMP TABLE invoices (id integer PRIMARY KEY, amount integer);
CREATE TEMP TABLE audit_batch_log (total bigint);
CREATE FUNCTION audit_batch() RETURNS trigger
    AS '$libdir/my_extension', 'audit_batch' LANGUAGE C;
CREATE TRIGGER batch AFTER INSERT ON invoices
    REFERENCING NEW TABLE AS added FOR EACH STATEMENT
    EXECUTE FUNCTION audit_batch();

INSERT INTO invoices VALUES (1, 10), (2, NULL), (3, 4);
DO $$ BEGIN
  IF (SELECT total FROM pg_temp.audit_batch_log) IS DISTINCT FROM 14 THEN
    RAISE EXCEPTION 'expected transition-table sum 14';
  END IF;
END $$;
ROLLBACK;
```

`newRows(T)` and `oldRows(T)` materialize typed results; struct fields match columns by position, including an empty store, and callers own decoded copies in SPI's destination context. Do not infer a row order or pair `OLD` and `NEW` by position: join them through a stable key such as `id`. These readers are not cursors; use the public session to prepare an explicit cursor when incremental reads are needed. If a relation has virtual generated columns, whole-row reads are unavailable; select a safe subset explicitly through `tables.session.queryTyped` instead.

The aliases, transition handle, session, readers, local plans, and cursors are callback-scoped. Deinitialize readers, then close cursors and their local plans, before `defer pgzx.spi.finish()` finishes the transition session. `SavedPlan` ownership is backend-scoped, but a transition session cannot keep or execute one; create and use it through an ordinary nested SPI session instead.

#### Event triggers

An event trigger observes database DDL; it is not a row or statement data trigger, has no `OLD`/`NEW` row, and cannot replace or skip a row. `sql.eventTrigger(symbol, callback)` exports one V1 handler for handwritten SQL only: the callback is `fn (*const sql.EventTrigger) void` or `!void`, takes no SQL arguments, and the SQL function returns `event_trigger`. Exporting the function does **not** activate it.

The following direct-registration example and SQL are runnable in a disposable database after installing `my_extension` at `$libdir/my_extension` as a superuser. The filtered `CREATE EVENT TRIGGER` is the explicit activation; the `NOTICE` from `CREATE TABLE` is the observable proof, and the final statements clean up both database objects.

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

fn audit(event: *const sql.EventTrigger) void {
    pgzx.elog.Notice(@src(), "event: {s}\n", .{event.tag});
}

comptime {
    pgzx.PG_MODULE_MAGIC();
    sql.eventTrigger("audit_ddl", audit);
}
```

```sql
CREATE FUNCTION audit_ddl() RETURNS event_trigger
    AS '$libdir/my_extension', 'audit_ddl' LANGUAGE C;
CREATE EVENT TRIGGER audit_changes
    ON ddl_command_end WHEN TAG IN ('CREATE TABLE', 'ALTER TABLE')
    EXECUTE FUNCTION audit_ddl();

CREATE TABLE audit_ddl_proof (id integer);
-- NOTICE:  event: CREATE TABLE

DO $$ BEGIN
  IF (SELECT evtevent = 'ddl_command_end'
             AND evttags = ARRAY['CREATE TABLE', 'ALTER TABLE']::text[]
      FROM pg_catalog.pg_event_trigger
      WHERE evtname = 'audit_changes') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'event-trigger binding differs from the requested filter';
  END IF;
END $$;

DROP TABLE audit_ddl_proof;
DROP EVENT TRIGGER audit_changes;
DROP FUNCTION audit_ddl();
```

`sql.EventTrigger` is invocation-local metadata: `.event`, `.tag`, `.command_tag`, and a version-dependent, read-only `.parse_tree`. Do not modify or retain the parse tree (or its children) after the callback returns. Its phase-specific typed SPI methods take a caller-owned `pgzx.spi.Session`: `commands(session)` is for `ddl_command_end`, `droppedObjects(session)` for `sql_drop`, and `rewrite(session)` for `table_rewrite`. They return typed owned copies in the session's destination context; defer each iterator's `deinit()` before `pgzx.spi.finish()`, retain neither the event, session, nor iterator after its scope, and keep copied results only while that context lives.

For generated extension SQL, declare both objects in `items`; this is the alternative to the direct export and handwritten SQL above, not a second export of `audit_ddl`:

```zig
const ddl = sql.ddl;

const Audit = ddl.eventTrigger("audit_ddl", "audit_ddl", audit);
pub const items = .{
    Audit,
    ddl.bindEventTrigger("audit_changes", Audit, .{
        .event = .ddl_command_end,
        .tags = &.{ "CREATE TABLE", "ALTER TABLE" },
    }),
};
```

Register those `items` with `ddl.register` in the backend root. `ddl.eventTrigger` generates only the zero-argument `RETURNS event_trigger` function; `ddl.bindEventTrigger` renders its separately named, database-wide binding after other objects. A handler can have multiple bindings. Binding names are database-wide and `CREATE EVENT TRIGGER` requires a superuser, so do not treat it as schema-local extension policy.

The supported events are `ddl_command_start`, `ddl_command_end`, `sql_drop`, and `table_rewrite` on PostgreSQL 15–19. `login` is available only on PostgreSQL 17–19, must be explicitly bound without tags, and is intentionally absent from the example. A failing login handler can prevent new connections; keep it brief, retain an already-open control connection for testing, and do not write on a standby. The executable [`ci/ddl/events.sql`](ci/ddl/events.sql) proof checks generated functions and filtered bindings, native DDL events, relocation, cleanup, privileges, and the separately isolated login case.

#### Parallel aggregates

Use `sql.parallelAggregate` to export the support roles for either an ordinary SQL-state aggregate or a managed `sql.AggregateState(T)` `internal` aggregate. The runnable SQL-state sum below ignores NULL inputs and keeps empty or all-NULL state as NULL; its exported symbols are the SQL support-function names.

##### SQL-state sum (runnable)

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

fn step(state: ?i64, input: ?i32) ?i64 {
    const n = input orelse return state;
    return (state orelse 0) + @as(i64, n);
}

fn combine(left: ?i64, right: ?i64) ?i64 {
    const r = right orelse return left;
    return (left orelse 0) + r;
}

fn final(state: ?i64) ?i64 {
    return state;
}

const parts = .{
    .step = .{ .symbol = "my_sum_step", .func = step },
    .combine = .{ .symbol = "my_sum_combine", .func = combine },
    .final = .{ .symbol = "my_sum_final", .func = final },
};

comptime {
    pgzx.PG_MODULE_MAGIC();
    sql.parallelAggregate(parts);
}
```

After installing the library above as `$libdir/my_extension`, run this in a disposable database. All three functions accept NULL, so leave them non-`STRICT`. Omitting `INITCOND` keeps the result NULL for empty and all-NULL inputs.

```sql
BEGIN;
CREATE SCHEMA pgzx_sum_example;
SET LOCAL search_path = pgzx_sum_example, pg_catalog;

CREATE FUNCTION my_sum_step(bigint, integer) RETURNS bigint
    AS '$libdir/my_extension', 'my_sum_step' LANGUAGE C IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION my_sum_combine(bigint, bigint) RETURNS bigint
    AS '$libdir/my_extension', 'my_sum_combine' LANGUAGE C IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION my_sum_final(bigint) RETURNS bigint
    AS '$libdir/my_extension', 'my_sum_final' LANGUAGE C IMMUTABLE PARALLEL SAFE;
CREATE AGGREGATE my_sum(integer) (
    SFUNC = my_sum_step,
    STYPE = bigint,
    COMBINEFUNC = my_sum_combine,
    FINALFUNC = my_sum_final,
    PARALLEL = SAFE
);

SELECT my_sum(x) FROM (VALUES (7), (NULL), (35)) AS numbers(x); -- 42
SELECT my_sum(NULL::integer);                                 -- NULL
SELECT my_sum(1) WHERE false;                                 -- NULL
ROLLBACK;
```

This checks the result, not the planner's choice of workers. For generated SQL, put `sql.ddl.parallelAggregate("my_sum", parts, .{ .parallel = .safe })` in `items` registered by `ddl.register` instead of direct registration, not both.

Parallel aggregates default to `UNSAFE`. Set `PARALLEL = SAFE` explicitly only after the operation is safe in workers: check every callback and any SQL it executes through SPI for parallel safety. Avoid writes, temporary-table access and dependencies on leader-local state. `INITCOND`, when used for a SQL-state aggregate, must be neutral for both `step` and `combine`, because PostgreSQL also combines partial states.

Use this only for associative, order-independent operations such as a sum. Order-sensitive work such as concatenation or “last” needs an order-preserving design; enabling parallelism does not make it correct. Our integration test uses a regular table rather than a `TEMP` scan and verifies `EXPLAIN (ANALYZE ...)` has launched workers, but the planner decides whether a particular query receives a parallel plan.

For managed state, `sql.AggregateState(T)` is an `internal` value owned by one aggregate group, not a scalar SQL type. Do not retain its wrapper or allocator. The `step`, `combine`, and `final` roles are non-STRICT, while `serial` and `deserial` transport roles are STRICT; managed aggregates cannot have `INITCOND`.

Empty managed state remains SQL NULL, and non-STRICT `combine` accepts an absent partial state. Copy input slices and nested data from the read-only right side of `combine` with the group allocator before retaining them. The [full dynamic-buffer fixture](ci/ddl/src/declarations.zig) shows `managedStep` setting `s.value` with data allocated by `s.allocator()` and `managedCombine` copying a borrowed transport buffer.

Supply `serial` and `deserial` callbacks that define and validate a byte format; never serialize pointers or raw Zig struct bytes, and do not expect an automatic destructor for `T`. Its [parallel integration check](ci/ddl/parallel.sql) uses a regular table and confirms a partial/final plan with launched workers.

#### Moving aggregates

`sql.movingAggregate(callbacks)` exports the support callbacks for one aggregate with independent `.plain` and `.moving` branches. The `.plain` branch has `step` and `final`. If it also has `combine`, it can reuse the full public `sql.parallelAggregate` descriptor; `serial`/`deserial` are available only for a managed `internal` plain branch with `combine`. Do not export the same symbols again through `sql.aggregate` or `sql.parallelAggregate`.

The moving `step` always returns a non-NULL forward state. `sql.Inverse(S)` makes removal explicit: return `.applied` with the exact replacement state, or `.restart` to make PostgreSQL recompute the frame. A Zig or PostgreSQL error remains an error; it is never a restart. PostgreSQL owns the frame and selects the branch. PostgreSQL also owns the managed-state memory context; `sql.AggregateState(T)` only exposes a wrapper and allocator for that context, so retain neither. A managed inverse mutates that value and returns `sql.Inverse(void)` (`.applied` or `.restart`). Plain and moving states (and `INITCOND`/`MINITCOND`) are independent, though inputs and results match. Both final callbacks only read their state because PostgreSQL may call them repeatedly.

This direct-registration example uses a zero-initialized `i64` total. Its support symbols are distinct, and the handwritten SQL declares exactly those symbols. It intentionally has no partial-combine role; use inputs and frame sizes whose total remains in the `i64` range.

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

fn add(state: i64, input: i32) i64 {
    return state + @as(i64, input);
}
fn remove(state: i64, input: i32) sql.Inverse(i64) {
    return .{ .applied = state - @as(i64, input) };
}
fn result(state: ?i64) ?i64 {
    return state;
}

const total_callbacks = .{
    .plain = .{
        .step = .{ .symbol = "example_total_plain_step", .func = add },
        .final = .{ .symbol = "example_total_plain_final", .func = result },
    },
    .moving = .{
        .step = .{ .symbol = "example_total_moving_step", .func = add },
        .inverse = .{ .symbol = "example_total_moving_inverse", .func = remove },
        .final = .{ .symbol = "example_total_moving_final", .func = result },
    },
};

comptime {
    pgzx.PG_MODULE_MAGIC();
    sql.movingAggregate(total_callbacks);
}

// Handwritten extension SQL for the direct registration above:
const extension_sql =
    \\CREATE FUNCTION example_total_plain_step(bigint, integer) RETURNS bigint
    \\    AS 'MODULE_PATHNAME', 'example_total_plain_step' LANGUAGE C IMMUTABLE STRICT;
    \\CREATE FUNCTION example_total_plain_final(bigint) RETURNS bigint
    \\    AS 'MODULE_PATHNAME', 'example_total_plain_final' LANGUAGE C IMMUTABLE;
    \\CREATE FUNCTION example_total_moving_step(bigint, integer) RETURNS bigint
    \\    AS 'MODULE_PATHNAME', 'example_total_moving_step' LANGUAGE C IMMUTABLE STRICT;
    \\CREATE FUNCTION example_total_moving_inverse(bigint, integer) RETURNS bigint
    \\    AS 'MODULE_PATHNAME', 'example_total_moving_inverse' LANGUAGE C IMMUTABLE STRICT;
    \\CREATE FUNCTION example_total_moving_final(bigint) RETURNS bigint
    \\    AS 'MODULE_PATHNAME', 'example_total_moving_final' LANGUAGE C IMMUTABLE;
    \\CREATE AGGREGATE example_total(integer) (
    \\    SFUNC = example_total_plain_step, STYPE = bigint,
    \\    FINALFUNC = example_total_plain_final, FINALFUNC_MODIFY = READ_ONLY,
    \\    INITCOND = '0', MSFUNC = example_total_moving_step,
    \\    MINVFUNC = example_total_moving_inverse, MSTYPE = bigint,
    \\    MFINALFUNC = example_total_moving_final, MFINALFUNC_MODIFY = READ_ONLY,
    \\    MINITCOND = '0'
    \\);
    \\SELECT i, example_total(x) OVER (
    \\    ORDER BY i ROWS BETWEEN 2 PRECEDING AND CURRENT ROW
    \\) FROM (VALUES (1, 4), (2, 8), (3, 2), (4, 5)) AS input(i, x);
;
```

PostgreSQL can choose the plain implementation for a window, including `OVER ()`, unbounded-preceding frames, volatile input expressions, or subqueries; therefore neither an inverse call nor partial aggregation is guaranteed for every frame. Legacy `sql.aggregate`, `sql.parallelAggregate`, and their DDL registrations still reject `OVER`.

For generated extension SQL, use `sql.ddl.movingAggregate(name, callbacks, options)` in an `items` declaration passed to `ddl.register`, instead of direct registration. `sql.ddl.MovingAggregateOptions` has independent `.plain` (`initial`, `step`, `final`, optional `combine`, `serial`, `deserial`) and `.moving` (`initial`, `step`, `inverse`, optional `final`) policies, plus `.parallel` (default `.unsafe`); every role policy is a `FunctionOptions`. It renders one `CREATE AGGREGATE`, including read-only final policies, and is the alternative to the handwritten SQL above. The executable [`ci/ddl/moving.sql`](ci/ddl/moving.sql) proof checks catalog policies, a separate partial/final aggregate plan with workers, and a sliding-frame result plus inverse call.

#### Streaming set-returning functions

`sql.streamFunction` exports a `ValuePerCall` set-returning function. Unlike materialized `sql.SetOf`/`sql.setFunction`, its factory creates state once and `next` supplies one row per request:

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

const Counter = struct {
    current: i32 = 0,
    limit: i32,

    pub fn next(self: *Counter) sql.StreamStep(?i32) {
        if (self.current >= self.limit) return .done;
        defer self.current += 1;
        return .{ .row = if (self.current == 1) null else self.current };
    }

    pub fn deinit(_: *Counter) void {}
};

fn countTo(n: i32) Counter {
    return .{ .limit = n };
}

comptime {
    sql.streamFunction("count_to", countTo);
}
```

```sql
CREATE FUNCTION count_to(integer) RETURNS SETOF integer
    AS 'MODULE_PATHNAME', 'count_to' LANGUAGE C STRICT;
SELECT * FROM count_to(3);
```

A `sql.StreamStep(?T)` with `.row = null` is a row containing SQL NULL; `.done` ends the stream. A factory may return `State` or `!State`, and `next` may return `sql.StreamStep(T)` or `!sql.StreamStep(T)`.

SQL arguments and state are copied into the stream context and survive between calls; retained backing storage cannot be factory stack locals. An injected `pg.FunctionCallInfo` is valid only for the factory call and must not be retained. `next` runs in per-call memory, so do not retain its temporary values. An optional `pub fn deinit(self: *State) void` runs exactly once after state creation, including after an error or target-list `LIMIT` stops early. It must not issue SQL or SPI calls, raise a PostgreSQL error, or depend on a deleted child context.

For example, `SELECT count_to(100000) LIMIT 1` can make one `next` call before cleanup. A function in `FROM` is not promised the same laziness because PostgreSQL may materialize its plan. A scalar or `sql.Composite` row is `SETOF`; an ordinary struct row is `RETURNS TABLE`, with fields mapped to columns by declaration order and SQL type. For generated extension SQL, use `ddl.streamFunction("count_to", "count_to", countTo, .{ .strict = true })` in `items` instead of the direct registration; `ddl.register` exports the symbol.

### SPI queries and ownership

Replace free `spi.query` / `spi.queryTyped` calls with `Session.query` / `Session.queryTyped`. `spi.connect()` now returns the session, which captures the caller's current memory context **before** entering SPI. For example, return a safe copy rather than a view into a freed result:

```zig
fn readLabel() ![]const u8 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try s.query("SELECT 'ready'::text", .{});
    defer rows.deinit();
    if (!rows.next()) return error.NoRows;
    return try rows.get([]const u8, 1);
}
```

Register cleanup in this order so Zig's reverse-order `defer` runs `rows.deinit()` **before** `spi.finish()`. Finish nested SPI frames in stack order: open a child session for nested queries, deinitialize its rows and finish it before querying through the parent session again. Parent rows can still be read while a child frame is active; their copy destination remains the parent's captured caller context. Do not query through a session whose frame is not on top, or access rows after their frame is finished. Deinitializing rows releases their tuple table and borrowed scratch and makes the iterator inert.

Columns are **one-based**: use `rows.get(i32, 1)` for an `int4` first column, not `i64`. Call `rows.next()` before reading: `false` means no row, whereas `(try rows.get(?i32, 1)) == null` means a present row contains SQL NULL. A non-optional read of NULL returns `error.UnexpectedNullValue`; a type mismatch returns `error.SqlTypeMismatch`, and a missing column returns `error.SPINoAttribute`, not NULL. With `queryTyped(?T, ...)`, the outer optional returned by `next()` distinguishes no row from the inner SQL NULL.

`rows.get` copies reference-backed values into the session's captured caller context. The returned text above survives both `rows.deinit()` and this `finish()`, **not** a later reset or deletion of that caller context. Choose a caller context that outlives the returned data; a child session's caller may itself be an outer SPI frame. `rows.getBorrowed` returns row-scoped views that must not escape the current row: they expire at the next `next()` call (including EOF) or `deinit()`. Keep the `Rows` value in place after borrowing. Detoasting may allocate, so borrowed reads do not promise zero allocations. These are materialized SPI results, not cursor streaming.

Rolling back a subtransaction invalidates query results and cursor batches created inside it, even when the session and cursor belong to the parent. Discard borrowed values immediately. On an invalidated batch, `next()` reports no more rows, `get` and `getBorrowed` return `error.SPIInvalidRowIndex`, and `deinit()` remains safe. Releasing a savepoint without rollback preserves its batches. Batches created before the savepoint are unaffected.

SPI statement text must not contain an embedded NUL. Queries, `spi.exec`, prepared statements and held cursor declarations return `error.InvalidSqlText` rather than executing the prefix before that byte. Bind binary data as `bytea` instead.

#### Choosing an SPI plan or cursor

Keep a **plan** to run a query again with new parameters. Keep a **holdable cursor** to resume the same result at its current position after a successful commit. Neither can move to another backend.

| Needed behavior | Open or retain | Cursor and navigation | What survives `spi.finish()`? |
|---|---|---|---|
| [Forward batches](#prepared-statements-and-cursors) | `p = try s.prepare(Params, sql)`; `p.cursor(params, options)` | `Cursor.fetch(count)` | Nothing; the `Plan` and cursor are session-local |
| [Reuse a forward plan](#saved-spi-plans) | `saved = try p.keep()`; `saved.cursor(s, params, options)` | `Cursor.fetch(count)` | `SavedPlan` only, not its cursor |
| [Navigate in both directions](#scrollable-spi-cursors) | `p = try s.prepareScroll(Params, sql)`; `p.cursor(params, options)` | `ScrollCursor.fetch(direction)` and `move(direction)` | Nothing; the `ScrollPlan` and cursor are session-local |
| Reuse a scroll plan | `saved = try p.keep()` on a `ScrollPlan`; `saved.cursor(s, params, options)` | `ScrollCursor.fetch(direction)` and `move(direction)` | `SavedScrollPlan` only, not its cursor |
| [Resume forward reads](#holdable-spi-cursors) | `s.openHold(Params, sql, params)` | `HoldCursor.fetch(s, count)` | The portal and position, including across commit |
| Resume bidirectional reads | `s.openHoldScroll(Params, sql, params)` | `HoldScrollCursor.fetch(s, direction)` and `move(s, direction)` | The portal and position, including across commit |

Every `fetch` returns a session-local `Rows` batch. Deinitialize it before `spi.finish()`, even for a held cursor. `keep()` consumes the local plan. Close saved plans with `try saved.close()` and held cursors with `try cursor.close(s)` in a current ordinary session. Transition-table sessions allow local plans and cursors only.

#### Prepared statements and cursors

`Session.prepare` binds a struct or tuple in declaration order (`$1`, `$2`, …). Reuse the plan with `query`, `queryTyped`, `exec` (returns an SPI status, not a row count), or `cursor`. A forward-only cursor fetches one batch at a time instead of materializing the whole result in one `Rows`.

```zig
fn sumSeries(stop: i32) !i64 {
    const session = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var plan = try session.prepare(struct { last: i32 },
        "SELECT generate_series(1, $1)");
    errdefer plan.close() catch {};
    var cursor = try plan.cursor(.{ .last = stop }, .{ .read_only = true });
    errdefer cursor.close() catch {};
    var total: i64 = 0;
    while (true) {
        var rows = try cursor.fetch(128);
        defer rows.deinit();
        if (!rows.next()) break;
        total += try rows.get(i32, 1);
        while (rows.next()) total += try rows.get(i32, 1);
    }
    try cursor.close();
    try plan.close();
    return total;
}
```

Fetch a positive count. Each batch owns its tuple table, and `limit` on the cursor bounds the total across batches. Do not reenter the same cursor from an executor hook: navigation or close during an active operation returns `error.SPIPlanBusy`. After SQL closes the portal, or if PostgreSQL catches a close error and leaves a failed portal, navigation returns `error.SPIClosed`. Explicit `close` and `finish` can still clean up a failed portal and will not close a replacement cursor with the same name. Close rows, cursor, and a session-local plan in that order before `finish()`. Do not copy owning handles or use them from another session. Propagate `PGErrorStack` immediately: only PostgreSQL transaction recovery permits more commands after a backend error.

A custom parameter encoder can open and finish a nested SPI session. It cannot finish the session that owns the parameters being encoded. In a transition-table session, keep `defer pgzx.spi.finish()` and propagate backend errors immediately: PostgreSQL releases the failed session on rollback so cleanup cannot mask the original SQLSTATE.

#### Saved SPI plans

`keep()` transfers, rather than copies, a prepared plan's native ownership to `spi.SavedPlan(Params)` and leaves the original `Plan` inert. It is an explicit retained plan, not automatic query caching: create it deliberately, do not copy it, and explicitly close it. A saved plan is backend-local and remains live through the creating SPI frame and transactions until `close()` or backend exit. Its `Rows` and forward-only `Cursor` instead belong to the supplied executing session; deinitialize rows and close cursors before that session's `finish()`. Only `keep()` transfers ownership to a saved plan.

The extension function below creates the plan in one SPI session, finishes that creator, then executes it in another session. `errdefer` handles an error path, while the success path closes the saved plan before returning.

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

const P = struct { n: i32 };

fn prepare() !pgzx.spi.SavedPlan(P) {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepare(P, "SELECT $1::integer + 1");
    return p.keep();
}

fn savedPlanAddOne(n: i32) !i32 {
    var plan = try prepare();
    errdefer plan.close() catch {};
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var rows = try plan.queryTyped(s, i32, .{ .n = n }, .{});
    defer rows.deinit();
    const result = (try rows.next()) orelse return error.NoRows;
    try plan.close();
    return result;
}

comptime {
    pgzx.PG_MODULE_MAGIC();
    sql.function("saved_plan_add_one", savedPlanAddOne);
}
```

```sql
CREATE FUNCTION saved_plan_add_one(integer) RETURNS integer
    AS '$libdir/my_extension', 'saved_plan_add_one' LANGUAGE C STRICT;

DO $$ BEGIN
  IF saved_plan_add_one(41) IS DISTINCT FROM 42 THEN
    RAISE EXCEPTION 'expected saved plan result 42';
  END IF;
END $$;

DROP FUNCTION saved_plan_add_one(integer);
```

A saved plan's `query`, `queryTyped`, `exec`, and `cursor` use the caller-supplied session's active frame. PostgreSQL owns native invalidation and replanning; `search_path` changes use its native plan-cache rules. pgzx neither caches a query automatically nor retries it. Each execution validates parameter and nested named-type identities against their exact current catalog OIDs, including typed NULL; a dropped/recreated named type requires closing the plan and preparing again.

A `SavedPlan.close()` needs no active creator SPI connection and preserves a pending backend error; it is cleanup, not transaction recovery. A local `Plan.close()` remains tied to its live creator session, so do not rely on it to clean up an unusable local frame after `PGErrorStack`. Saved plans cannot be kept or executed through a `connectTransitions()` session (`error.SPITransitionPlan`); use an ordinary nested SPI session if a transition callback needs one.

#### Scrollable SPI cursors

`Session.prepareScroll(Params, statement)` creates a `spi.ScrollPlan(Params)` with native `SCROLL`; `keep()` transfers it to `spi.SavedScrollPlan(Params)`. Open a local plan with `plan.cursor(params, options)` or a saved one with `saved.cursor(session, params, options)` to obtain a `spi.ScrollCursor`; close the saved plan with fallible `try saved.close()`.

Scrolling and `.read_only` are independent; `ScrollCursorOptions` has no cumulative `limit` because each navigation chooses its own batch.

```zig
const pgzx = @import("pgzx");

fn scrollThird(stop: i32) !?i32 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    var p = try s.prepareScroll(struct { n: i32 }, "SELECT i FROM generate_series(1,$1) AS i ORDER BY i");
    errdefer p.close() catch {};
    var c = try p.cursor(.{ .n = stop }, .{ .read_only = true });
    errdefer c.close() catch {};
    const advanced = try c.move(.{ .forward = 4 });
    const result: ?i32 = if (advanced < 3) null else blk: {
        var rows = (try c.fetch(.{ .backward = 1 })).typed(i32);
        defer rows.deinit();
        break :blk try rows.next();
    };
    try c.close();
    try p.close();
    return result;
}

comptime {
    pgzx.PG_MODULE_MAGIC();
    pgzx.sql.function("scroll_third", scrollThird);
}
```

```sql
CREATE FUNCTION scroll_third(integer) RETURNS integer
    AS '$libdir/my_extension', 'scroll_third' LANGUAGE C STRICT;

DO $$ BEGIN
  IF scroll_third(5) IS DISTINCT FROM 3 OR scroll_third(2) IS NOT NULL
      OR scroll_third(3) IS DISTINCT FROM 3 OR scroll_third(4) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'unexpected scroll_third result';
  END IF;
END $$;

DROP FUNCTION scroll_third(integer);
```

`move(.{ .forward = 4 })` returns actual advancement. For 2 it returns 2, skips the backward fetch, and returns NULL; with exactly 3 it ends past EOF, while with 4 or 5 it lands on row 4. In every 3, 4, and 5 case, the backward fetch returns row 3.

`fetch` and `move` take the same `CursorDirection`: finite `.forward` and `.backward` counts are 0 through `LONG_MAX - 1`, where zero reads or moves to the current row; `.forward_all` and `.backward_all` explicitly request ALL. `.absolute` and `.relative` accept `-LONG_MAX` through `LONG_MAX`; absolute 1 is first, -1 is last, and 0 is before first. `.relative = 0` reads or moves at the current row without changing position. An empty EOF fetch is not permanent: navigate in the other direction to read again.

`move` returns the actual native `SPI_processed` count, not a position or requested distance: `MOVE ABSOLUTE 3` returns 1 when row 3 exists. `fetch` returns a `Rows` batch, and `Rows.typed(T)` transfers it to the typed iterator that must be deinitialized.

PostgreSQL owns position, snapshots, and strategy: it may materialize a plan for backward scans, a negative absolute position may traverse the whole result, and ALL can materialize a large batch. pgzx neither caches rows nor replays or rewrites the statement; volatile expressions can be evaluated again. PostgreSQL rejects `SCROLL` with `FOR UPDATE` or `FOR SHARE` (`SQLSTATE 0A000`); pgzx does not fall back to `NO SCROLL`. Propagate `PGErrorStack` immediately; only PostgreSQL transaction recovery permits later commands.

On PG15–19, direct writable DML `RETURNING` with `SCROLL` can expose zero result columns. pgzx closes that broken portal and returns `error.SPINotCursor` before executing writes; use an ordinary forward plan, or explicitly write `WITH changed AS (... RETURNING ...) SELECT ... FROM changed`. pgzx does not rewrite queries.

A local `ScrollPlan`, its cursor, and each fetched batch are bound to their execution frame; close batches, cursor, and plan before `finish()`. A `SavedScrollPlan` is backend-local, but every cursor opened from it still belongs to the supplied active session. Do not copy owning handles. A transition-table session may use a local scroll plan, but cannot keep one or execute a saved scroll plan; use an ordinary nested session for that work.

`Session.prepare` remains `NO SCROLL`: its cursor accepts only positive finite `fetch` counts, keeps its cumulative `limit`, and has no backward operations.

#### Holdable SPI cursors

A holdable cursor retains a particular portal and its position across SPI frames and a successful commit in the same backend. Transaction pooling cannot guarantee that later calls use the same backend. A saved plan instead retains a plan for later executions; it does not retain a cursor or its results. Store the single-owner handle in backend-local storage that outlives each call, and do not copy it or transfer it between backends.

Build the following Zig source as the `my_extension` library using your pgzx extension project's build, and install it as `$libdir/my_extension`. Run the SQL in one connection to a disposable database. Each function opens a fresh SPI frame; `hold_stop` explicitly closes the portal.

```zig
const pgzx = @import("pgzx");
const sql = pgzx.sql;

var held: ?pgzx.spi.HoldCursor = null;

fn holdStart(n: i32) !void {
    if (held != null) return error.CursorAlreadyOpen;
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    held = try s.openHold(struct { n: i32 },
        "SELECT i FROM generate_series(1, $1) AS i ORDER BY i", .{ .n = n });
}

fn holdNext() !?i32 {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (held) |*cursor| {
        var rows = (try cursor.fetch(s, 1)).typed(i32);
        defer rows.deinit();
        return try rows.next();
    }
    return error.NoCursor;
}

fn holdStop() !void {
    const s = try pgzx.spi.connect();
    defer pgzx.spi.finish();
    if (held) |*cursor| {
        try cursor.close(s);
        held = null;
    }
}

comptime {
    pgzx.PG_MODULE_MAGIC();
    sql.function("hold_start", holdStart);
    sql.function("hold_next", holdNext);
    sql.function("hold_stop", holdStop);
}
```

```sql
CREATE FUNCTION hold_start(integer) RETURNS void
    AS '$libdir/my_extension', 'hold_start' LANGUAGE C STRICT VOLATILE;
CREATE FUNCTION hold_next() RETURNS integer
    AS '$libdir/my_extension', 'hold_next' LANGUAGE C VOLATILE;
CREATE FUNCTION hold_stop() RETURNS void
    AS '$libdir/my_extension', 'hold_stop' LANGUAGE C VOLATILE;

BEGIN;
SELECT hold_start(4);
SELECT hold_next(); -- 1
COMMIT;
SELECT hold_next(); -- 2
SELECT hold_stop();

DROP FUNCTION hold_start(integer);
DROP FUNCTION hold_next();
DROP FUNCTION hold_stop();
```

`openHold(Params, statement, params)` opens a forward-only `spi.HoldCursor`; `fetch(session, count)` requires a positive count below `LONG_MAX`. `openHoldScroll` opens a `spi.HoldScrollCursor` with `fetch(session, direction)` and `move(session, direction)` using the `CursorDirection` rules above. Both bind struct or tuple parameters in declaration order as `$1`, `$2`, and so on; use `struct {}` and `.{}` for no parameters. Values are bound, not interpolated. The query must be a single cursor-compatible SELECT; PostgreSQL rejects row locking, data-modifying CTEs, direct DML RETURNING, and restricted execution contexts. Opening uses a utility command, so call it in a context that permits it; do not mark these functions read-only or immutable.

Utility hooks must not replace the portal while `DECLARE` is running. pgzx rejects a replacement with different statement text without closing it, but cannot distinguish a substitution that retains the same declaration text.

Each operation requires a current healthy ordinary SPI session, not a transition-table session. Deinitialize each fetched batch before finishing its frame; a typed iterator owns the transferred batch. Copies belong to that session's destination context, and borrowed values cannot outlive their row. SQL NULL is not EOF. A held handle does not retain the session or its rows.

The first successful commit persists the portal and its position; a rollback of the creating transaction or savepoint invalidates it. A later rollback does not rewind a persisted cursor; navigation follows PostgreSQL's native portal semantics. SQL `CLOSE`, `CLOSE ALL`, `DISCARD ALL`, or disconnect also releases it. Close explicitly when finished: SPI finish alone does not close a held portal. An invalidated handle cannot fetch; closing it is harmless. In this example, call `hold_stop()` after invalidation to clear the optional before opening another cursor. Propagate `PGErrorStack` immediately and let PostgreSQL recover the transaction.

At commit PostgreSQL materializes outstanding forward-only rows; a scrollable cursor may rewind and materialize the whole result, re-evaluating volatile expressions already read. Prefer forward-only for volatile queries, or commit before the first scroll fetch. Commit can be expensive, consume memory, or spill to temporary files; a small fetch size does not bound that work. Use SQL `LIMIT` to bound the result.

### Testing your extension

pgzx provides two types of automatic tests: pg_regress tests and unit tests. The [pg_regress tests](https://www.postgresql.org/docs/current/regress.html) work similar with the way they work for C extensions. You provide inputs in a `sql` folder and expected outputs in the `expected` folder, and then you can run them like this:

```sh
zig build pg_regress
```

Under the hood, this calls the `pg_regress` tool from the Postgres build. Relative fixture and output paths are resolved from the directory containing the project's `build.zig`, even when you invoke Zig from a subdirectory.

For unit tests, we would like to run tests in a Postgres instance, so that the unit tests compile in the same environment as the tested code, and so that the tests can call Postgres APIs. In order to do this, pgzx registers a custom `run_tests` function via the Function manager. This function can be called from SQL (`SELECT run_tests();`) and it will run the unit tests.

A test suite is a Zig struct for which each function whose name starts with `test` is a unit test. To register a test suite, you would typically do something like this:

```zig
comptime {
    pgzx.testing.registerTests(@import("build_options").testfn, .{Tests});
}
``` 

The `build_options.testfn` options should be defined via `build.zig`. For an example on how to do that, check out the `char_count_zig` or the `pgaudit_zig` sample extensions.

Note that you can only call the `pgzx.testing.registerTests` function once per extension. If your extension has multiple modules/files, you should call it like this:

```zig
 comptime {
    pgzx.testing.registerTests(@import("build_options").testfn, .{
         @import("module1.zig").Tests,
         @import("module2.zig").Tests,
         @import("module2.zig").Tests,
    });
}
```

To run pgzx's unit and regression tests, use `./ci/run.sh` after selecting and preparing the local PostgreSQL installation. The script runs the unit and SQL suites on two fresh clusters with private Unix sockets: first without the server opt-in, then with the extra fixtures enabled. To use the root `zig build unit` target directly, pass `-Dtest-socket` with the socket directory of a disposable instance:

```sh
zig build unit -p "$PG_HOME" -Dtest-socket="$PGHOST"
```

The target installs the test extension, calls `SELECT run_tests();`, and runs the SQL regressions in a dedicated database that `pg_regress` recreates. Do not point it at a shared PostgreSQL instance.

The manual run works without `PGZX_TEST_DISPOSABLE`. To also exercise catalog changes, the one named-type transition fixture, stream layout changes, database-wide event triggers and the extra libpq tests, start the disposable **postmaster** with `PGZX_TEST_DISPOSABLE=1` and create the `pgzx_reset_wait` database for the reconnect test. The named-type fixture creates a schema; the remaining transition fixtures use temporary objects and run without this opt-in. Setting the flag only on Zig or `psql` does not enable these fixtures. For shared state tests, run `zig build install-unit -p "$PG_HOME"` before starting the server and preload `pgzx_unit` via `shared_preload_libraries`. `./ci/run.sh` prepares all of these fixtures automatically.

## Status/Roadmap

Expect breaking changes before 1.0. See the [migration guide](#migration-guide) when upgrading an existing extension.

The project supports Zig 0.17.1 on Linux. PostgreSQL version support:

- PostgreSQL 14 — end of upstream support; not supported by pgzx.
- [x] PostgreSQL 15 — supported.
- [x] PostgreSQL 16 — supported.
- [x] PostgreSQL 17 — supported.
- [x] PostgreSQL 18 — supported; default Nix development shell.
- [x] PostgreSQL 19 — supported.

`pgzx.lwlock` exposes the system locks available in the selected server headers. For example, `pgzx.lwlock.AddinShmemInit()` returns `*pg.LWLock`. Use `@hasDecl(pgzx.lwlock, "ShmemIndex")` for version-dependent locks: `ShmemIndex` is absent on PG19. `WaitEventExtension` remains an alias of `WaitEventCustom` on PG17–19.

Call `pgzx.shmem.registerSharedState(State, &state)` during shared preload with a persistent pointer slot (`var state: *State = undefined;` at module scope). The address can be selected at runtime. Registering the same slot again is harmless; a different slot for the same type raises a PostgreSQL error.

On PostgreSQL 19, omit `HTab.Options.segment_size` and `dir`: PostgreSQL now chooses the internal hash layout, and pgzx rejects those options with `UnsupportedHashLayout`. For shared hash tables, `initShmem` uses `max_size` as the capacity; a separate `init_size` only applies on PostgreSQL 15–18.

To reserve space for a default-layout shared table on PostgreSQL 15–19, use `pg.hash_estimate_size(max_size, @sizeOf(Table.Entry))`. On PostgreSQL 15–18, `try options.getSharedSize()` counts only the header and directory, not the entries. It now returns `error.InvalidHashDirectory` for missing, variable, nonpositive or oversized directories. Set `dir.init_size` and `dir.max_dsize` to the same positive value for a fixed directory.

* Utilities
  * [x] Logging
  * [x] Error handling
  * [x] Memory context allocators
  * [x] Function manager (raw ABI and legacy converters)
  * [x] Background worker process
  * [x] LWLocks
  * [x] Signals and interrupts
  * [x] String formatting
  * [x] SPI query execution and result scanning
  * [x] Test creating and attaching to a shared hash table from separate PostgreSQL 19 backends
  * PostgreSQL data structure wrappers:
    * Array-based list (`List`)
        * [x] Pointer list
        * [x] Integer list (`IntList`)
        * [x] OID list (`OidList`)
    * [x] Singly linked list
    * [x] Doubly linked list
    * [x] Hash tables
* [Typed SQL API](#function-manager)
  * [x] Shared `sql.describe` and `sql.signature` metadata, checked `sql.function` exports, typed NULL/domain guards and SQL NULL via `?T`
  * [x] Scalar `boolean`, signed integers, floats, `text`, `oid`, `name`, `"char"`, `cstring`, `bytea`, `uuid`, JSONB/numeric, temporal, interval and network values
  * [x] [Named enums, composites and custom base codecs](#named-values-composites-and-custom-codecs), including exact catalog identity and ownership checks
  * [x] [Multidimensional arrays](#native-values-and-arrays) with lower bounds and nullable elements
  * [x] [Opt-in target-object generated extension SQL](#opt-in-generated-extension-sql), catalog-collision guards and an external consumer fixture
  * [x] [Materialized set-returning functions, ordinary aggregates and row/statement triggers](#sets-aggregates-and-triggers)
  * [x] [Parallel aggregates](#parallel-aggregates), including SQL-state and managed `internal` state
  * [x] [Moving aggregates](#moving-aggregates), with independent plain/moving state, explicit inverse restart, and generated DDL
  * [x] [ValuePerCall streaming set-returning functions](#streaming-set-returning-functions)
  * [x] [Event triggers](#event-triggers), typed metadata, typed SPI projections, and explicit generated bindings
  * [x] [SPI sessions](#spi-queries-and-ownership), caller-owned results, row-scoped borrowed reads, mixed scalar rows and session-scoped prepared queries/cursors
  * [x] Preserve PostgreSQL errors and SQLSTATE across Zig cleanup
  * [x] Compile a standalone extension and reject unsupported signatures in CI
* Server callbacks
  * [x] [Transition tables](#transition-tables), typed materialized reads and explicit SPI transition sessions
* SPI plans and cursors
  * [x] [Saved SPI plans](#saved-spi-plans)
  * [x] [Scrollable SPI cursors](#scrollable-spi-cursors)
  * [x] [Holdable SPI cursors](#holdable-spi-cursors)
* Development environment
  * [x] Repeat the [PostgreSQL source build](#postgres-debug-build) from a pinned release tag (`REL_18_4`) and run a test extension on both installations.
  * [x] Compile example extensions against PostgreSQL server headers
  * [x] Run unit and SQL regression tests against an isolated PostgreSQL instance
  * [x] Run `./test.sh` in the standalone starter template to build and install the extension, run SQL regressions against a disposable PostgreSQL instance, and clean up on success or failure.
* Documentation
  * [x] Regenerate the [API reference](#docs) with Zig 0.17.1 and PostgreSQL 19 headers.
* Packaging
  * [x] Support [native Zig package installation](#add-pgzx-to-a-zig-project) and verify that a second project can build the starter from the shared cache without downloading pgzx again.



## Contributing

Maintainers: see [Merging and releasing pgzx](RELEASING.md) for the package, CI and tag checks.

### Development shell and local installation

We use Nix to provide a local development shell.
This ensures that we have a stable environment with all dependencies available
in the expected versions. This is especially important with Zig, which is still
in active development.

For this purpose it is possible to use this project as input in downstream
flake files as well.

The tools we use also require some environment variables set, which are already
pre-configured in the develpment shell.

We would recommend the [nix-installer from DeterminateSystems](https://github.com/DeterminateSystems/nix-installer). The
installer enables Nix Flakes (used by this project) out of the box and also
provides an uninstaller.

If you want to try out the project without having to install Nix on your
system, you can do so using Docker. You can build the docker image by running
the `dev/docker/build.sh` script. The docker image is named `pgzx:latest`.

The default development shell uses Postgres 18. You can also select any supported version explicitly:

```sh
$ nix develop          # Postgres 18
$ nix develop .#pg15
$ nix develop .#pg16
$ nix develop .#pg17
$ nix develop .#pg18
$ nix develop .#pg19
```

Each shell relocates its selected version into `out/<major>` when you run `pglocal`; `pguse <major>` switches `out/default` between already-relocated installations.

If you want to use docker instead, run:

```
$ ./dev/docker/run.sh
```


NOTE:
We also provide a `.envrc` file to automatically enter the development shell when entering
the projects folder. If you use direnv you can enable the environment via `direnv allow`.

The nix configuration already installs PostgreSQL, but for testing we want to
have a local postgres installation where we can install our test extensions in.

We use `pglocal` to relocate the existing installation into our development environment:

```
$ pglocal
...

$ ls out
18  default
```

The `out/default` folder is a symlink to the postgres installation currently in use.

Having a local installation we want to create a local database and user:

```
$ pginit
...
```

This creates a local database named `postgres`. The script allows us to configure an alternative name for the cluster, database, or user. This allows us to create multiple clusters within our current installation.

We can start and stop the database using `pgstart` and `pgstop`. Let's test our current setup:

```sh
$ pgstart
$ psql -U postgres -c 'select version()'
```

The result should report the PostgreSQL version selected by the active Nix shell.

This project has a few example extensions. We will install and test the `char_count_zig` extension next:

```sh
$ cd examples/char_count_zig
$ zig build -freference-trace -p $PG_HOME
$ psql  -U postgres -c 'CREATE EXTENSION char_count_zig;'
CREATE EXTENSION
$ psql  -U postgres -c "SELECT char_count_zig('aaabc', 'a');"
INFO:  input_text: aaabc

INFO:  target_char: a

INFO:  Target char len: 1

 char_count_zig
----------------
              3
(1 row)
```

For a split PostgreSQL installation, where `pg_config --pkglibdir` is outside the installation prefix, set the module destination explicitly when deploying:

```sh
pg_home=$(dirname -- "$(pg_config --bindir)")
zig build -p "$pg_home" --prefix-lib-dir "$(pg_config --pkglibdir)"
```

With a separate staging prefix, Zig keeps the modules under that prefix's `lib/` by default. When a `Project` registers both `installExtensionLib()` and `installExtensionDir()`, both steps check the module destination before copying files. For an independent SQL-only target, use `proj.pgbuild.addInstallExtensionDir("extension")` instead.

Run the sample extension's `pg_regress` tests only on a disposable server: `pg_regress` recreates its test database. Set `PGHOST` to the private socket directory and use the same installation prefix as the unit tests so the normal library replaces the test build:

```
$ zig build -p "$PG_HOME" pg_regress --verbose
# using postmaster on Unix socket, port 5432
ok 1         - char_count_test                            10 ms
1..1
# All 1 tests passed.
```

### Debugging the unit tests

Because Postgres manages the actual processes and starts a new process for each client we must attach our debugger to an existing session.

To debug an extension that exposes a function, like the unit tests, first start a SQL session:

```
$ psql -U postgres
```

In order to attach our debugger to the session we need the PID for your current process:

```
postgres=# select pg_backend_pid();
 pg_backend_pid
----------------
          14985
(1 row)
```

If we want to set breakpoints we must also ensure that our extensions library has been loaded. You might have to drop and re-create an the test function in case you can't set a breakpoint (this will force Postgres to load the library):

```
postgres=# DROP FUNCTION run_tests;
CREATE FUNCTION run_tests() RETURNS INTEGER AS '$libdir/pgzx_unit' LANGUAGE C IMMUTABLE;
```

Now we can attach our debugger and set a breakpoint (See your debuggers documentation on how to attach):

```
$ lldb -p 14985
(lldb) b hsearch.zig:117
...
(lldb) c
```

You can set breakpoints in your Zig based extension in C sources given you have all debug symbols available.

With our breakpoints set we want to start the testsuite:

```
postgres=# SELECT run_tests();
```


### Postgres debug build

The default development shell and scripts relocated the Nix postgres installation into the `out` folder only. When debugging an extension in isolation this is normally all you need. But in case you need to debug and step into the Postgres sources as well it is helpful to have a debug build available.

This project provides a second development shell type that provides tooling to fetch and build Postgres in debug mode.

Select the `debug` shell to start a shell with required development tools:

```
nix develop '.#debug'
```

For a repeatable debug build, pin a release tag instead of following a moving branch. Start from the repository root in the debug shell:

```sh
mkdir -p "$PWD/out"
work=$(mktemp -d "$PWD/out/pg18.XXXXXXXX")
WORKDIR="$work" pgbuild --branch REL_18_4
git -C "$work/postgresql_src" rev-parse HEAD
"$work/local/bin/pg_config" --version
```

Expect commit `f5cc81719e6da4cbdb1f797c48b693e91018153a` and `PostgreSQL 18.4`. To use an existing Git mirror, add `--repo /path/to/postgres` to `pgbuild`. Two clean builds from this tag each ran `char_count_zig` on a fresh server. This verifies the source revision and procedure, not byte-identical binaries: build paths and toolchain settings can differ.

For this custom work directory, build extensions with `PG_CONFIG="$work/local/bin/pg_config" zig build -p "$work/local"` from the extension directory. A full `pgbuild` refuses a nonempty source directory and stops at the first failed stage. Use the same `WORKDIR` with `pgbuild configure`, `pgbuild build` or `pgbuild install` for intentional incremental work.

Without a `WORKDIR` override, `pgbuild` uses `out/postgresql_src` for sources and `out/postgresql_src/build` for the [Meson](https://mesonbuild.com/) and [Ninja](https://ninja-build.org/) build, including the `compile_commands.json` file for your editor.

Optionally symlink the `compile_commands.json` file:

```
$ ln -s build/compile_commands.json out/postgresql_src/compile_commands.json
```

The local build will be installed in `out/local`. To switch to the local Postgres build and ensure that your extension builds against it use:

```
$ pguse local

```

Note: Delete the `.zig-cache` folder when switching to another Postgres installation to ensure that your extension is rebuilt properly against the new version.


### Debugging Zig standard library and build script support

To debug Zig build scripts or the standard library all you need is the original sources. No additional build step is required. Use the same source version as the compiler selected by the development shell:

```
$ zig version
0.17.1
```

You can clone and checkout the matching release with the `ziglocal` helper:

```
$ ziglocal clone --branch 0.17.1
```

This command clones the `0.17.1` release into the `./out/zig` directory.

Now when building the test extensions you can use the `--zig-lib-dir` CLI flag to tell the compiler to use an alternative library:

```
$ zig build install-unit -p "$PG_HOME" --zig-lib-dir "$PRJ_ROOT/out/zig/lib"
```

The zig compiler will now use the local checkout to build the `build.zig` file and your project.


### Debugging Zig compiler/linker

As Zig is still in development, you might have the need to build the Zig toolchain yourself, maybe in debug mode.

The `debug` shell installs the additional dependencies that you need to build Postgres or the Zig compiler yourself.

```
nix develop '.#debug'
```

To debug the exact version used by the project, first confirm the pinned release:

```
$ zig version
0.17.1
```

Then checkout and compile that release:

```
$ ziglocal --branch 0.17.1
```

This step will take a while. You will find the compiler and library of your local debug build in the `out/zig/build/stage3` directory.

## Q&A

### Which Zig version do you support?

The project supports Zig 0.17.1. The compiler, build system, and standard library evolve together, so using another Zig version is likely to fail.

The Nix development shell obtains Zig 0.17.1 from [zig-overlay](https://github.com/mitchellh/zig-overlay), with the exact overlay revision recorded in `flake.lock`. We recommend using the project development shell when building or testing the examples.

If you do not want to install Nix locally, build and run the provided development container with `./dev/docker/build.sh` and `./dev/docker/run.sh`.


### Where is my extension installed?

By default the zig build system installs all artifacts into the local `zig-out` folder.

For example we can see that behavior when building the `char_count_zig` extension:

```
$ cd examples/char_count_zig
$ zig build
$ find zig-out
zig-out
zig-out/lib
zig-out/lib/char_count_zig.dylib
zig-out/share
zig-out/share/postgresql
zig-out/share/postgresql/extension
zig-out/share/postgresql/extension/char_count_zig.control
zig-out/share/postgresql/extension/char_count_zig--0.1.sql
```

If you are not sure whether the build system puts all files into the correct location or in case you generate code it can be helpful to debug your build scripts to install into `zig-out`.

To install the extension with your local Postgres instance you need to pass the path prefix where postgres was installed to using the `-p` flag:

```
$ zig build -p <path/to/postgres>
```

You can run `dirname $(pg_config --bindir)` from your shell to find the installation prefix. We set `PG_HOME` to the expected path in the development shell, assuming you use the `pglocal` or `pgbuild` scripts to prepare a local postgres installation for development.

## See also

* [pgrx](https://github.com/pgcentralfoundation/pgrx) - Similar project but for Rust, it served as an inspiration for this project. 
* [pg_tle](https://github.com/aws/pg_tle) - Trusted Language Extensions for PostgreSQL.

## License

pgzx is licensed under the [Apache License 2.0](LICENSE). The checked-in API reference includes Zig standard library sources under the [Zig MIT license](docs/LICENSE-Zig) and translated server headers covered by the [PostgreSQL license](docs/COPYRIGHT-PostgreSQL).

## Support

For questions or bugs specific to this fork, [open an issue in spa-28/pgzx](https://github.com/spa-28/pgzx/issues). Please include the pgzx revision, `zig version` and `pg_config --version`.

Original pgzx project by [Xata](https://xata.io).


[docs_Log]: https://xataio.github.io/pgzx/#A;pgzx:elog.Log
[docs_Info]: https://xataio.github.io/pgzx/#A;pgzx:elog.Info
[docs_Notice]: https://xataio.github.io/pgzx/#A;pgzx:elog.Notice
[docs_Warning]: https://xataio.github.io/pgzx/#A;pgzx:elog.Warning
[docs_Error]: https://xataio.github.io/pgzx/#A;pgzx:elog.Error
[docs_ErrorThrow]: https://xataio.github.io/pgzx/#A;pgzx:elog.ErrorThrow
[docs_Context]: https://xataio.github.io/pgzx/#A;pgzx:err.Context
[docs_wrap]: https://xataio.github.io/pgzx/#A;pgzx:err.wrap
[docs_createAllocSetContext]: https://xataio.github.io/pgzx/#A;pgzx:mem.createAllocSetContext
[docs_MemoryContextAllocator]: https://xataio.github.io/pgzx/#A;pgzx:mem.MemoryContextAllocator
[docs_PG_FUNCTION_V1]: https://xataio.github.io/pgzx/#A;pgzx:PG_FUNCTION_V1
