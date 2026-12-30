# Changelog

This changelog covers the independently maintained [spa-28/pgzx](https://github.com/spa-28/pgzx) fork. The baseline for its first release is [v0.3.0](https://github.com/xataio/pgzx/tree/v0.3.0) from [xataio/pgzx](https://github.com/xataio/pgzx).

## 0.4.0 — 2026-12-30

**Rebuild extensions with Zig 0.17.1 and the headers of the PostgreSQL major version that will load them.** This release targets Linux and PostgreSQL 15–19. The default Nix development shell uses PostgreSQL 18; the checked-in [API reference](docs/) uses PostgreSQL 19 headers.

### Breaking changes and migration

- This fork has its own Zig package fingerprint. Replace the old dependency URL and hash together. After the tag is published, follow the [installation instructions](README.md#add-pgzx-to-a-zig-project) and pin the same revision in Nix. The extension's own version is independent of the library version.
- `spi.connect()` and `spi.connectNonAtomic()` return a `Session`. Move `query`, `queryTyped` and `convProcessed` calls to that session. Use `rows.get(T, column)` with one-based columns instead of `spi.convBinValue`. Deinitialize results before `spi.finish()`. `spi.exec` and `spi.finish` remain free functions. See the [migration guide](README.md#migration-guide).
- System lock accessors now follow the selected server headers. `ShmemIndex` is absent on PostgreSQL 19. For shared hash tables, handle errors from `getSharedSize()` on PostgreSQL 15–18 and omit `segment_size` and `dir` on PostgreSQL 19. See [server-specific guidance](README.md#statusroadmap).
- Build scripts use Zig's native build steps. `addRegress` returns `*std.Build.Step.Run` instead of `*RunExec`. Pass `ext.step`, not `&ext.step`, to `dependOn` for an `InstallExtension`. PostgreSQL bindings are generated with `translate-c` at build time.
- SQL text containing an embedded NUL is rejected instead of running a truncated command. SPI returns `error.InvalidSqlText`; the affected libpq query methods return `error.SendFailed`.

### Added

- [Typed SQL functions](README.md#function-manager) with compile-time signature checks, `?T` for SQL NULL, and runtime validation of PostgreSQL types. The low-level FMGR API remains available.
- [Native values and arrays](README.md#native-values-and-arrays), including `bytea`, UUID, JSONB, numeric, date/time, interval, inet, CIDR and multidimensional arrays with lower bounds and nullable elements. [Named types and codecs](README.md#named-values-composites-and-custom-codecs) support enums, composite arguments and results, and custom base types.
- Materialized and [streaming](README.md#streaming-set-returning-functions) set-returning functions, ordinary, [parallel](README.md#parallel-aggregates) and [moving](README.md#moving-aggregates) aggregates, row and statement triggers, [transition tables](README.md#transition-tables) and [event triggers](README.md#event-triggers).
- [Optional SQL generation](README.md#opt-in-generated-extension-sql) from Zig declarations. Extensions can continue to ship handwritten installation SQL.
- [Prepared SPI plans and cursors](README.md#choosing-an-spi-plan-or-cursor). Save a plan to execute it in another SPI session on the same backend, or use a `WITH HOLD` cursor to resume a result after commit. Forward-only and scrollable cursors are available. Fetched rows still belong to the fetching session.

### Fixes and testing

- Preserve PostgreSQL errors and SQLSTATE across Zig callback cleanup and fall back to a static message if logging cannot allocate. Invalidate SPI batches on subtransaction rollback and reject navigation on failed portals.
- Recheck materialized results and composite input types after callback-side DDL. Reject a whole NULL expanded composite in a materialized set rather than substituting an all-NULL tuple. Check for nullable aggregate state when generating SQL without an initial value.
- Correct memory-context allocation and alignment handling, varlena access, libpq connection handling and version-dependent PostgreSQL interfaces.
- Support split PostgreSQL installation layouts and explicit libpq library paths for non-native targets. Include the manifest, README and license in the Zig package so a second project can use the shared cache.
- Exercise standalone extension builds, rejected signatures, generated DDL and SQL regressions on PostgreSQL 15–19. Run database tests on disposable clusters, not an existing installation's data directory.
