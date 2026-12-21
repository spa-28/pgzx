#!/usr/bin/env bash
set -euo pipefail
if [[ -n ${PGZX_POSTGRES_VERSION:-} ]]; then
	version=$("${PG_CONFIG:-pg_config}" --version)
	if [[ ! $version =~ ^PostgreSQL[[:space:]]([0-9]+) ]] ||
		[[ ${BASH_REMATCH[1]} != "$PGZX_POSTGRES_VERSION" ]]; then
		printf 'Expected PostgreSQL %s, got %s\n' "$PGZX_POSTGRES_VERSION" "$version" >&2
		exit 1
	fi
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/pgzx-api.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
unset DESTDIR
ln -s "$root" "$work/pgzx"
mkdir "$work/app"
cp -R "$root/nix/templates/init/"{build.zig,build.zig.zon,extension,src} "$work/app/"
sed -i 's|\.url = .*|.path = "../pgzx",|' "$work/app/build.zig.zon"
cd "$work/app"
probe() {
	printf '%s\n' 'const z = @import("pgzx");' 'comptime { z.PG_MODULE_MAGIC(); z.sql.function("probe", probe); }' "$1" >src/main.zig
}
probe 'fn probe(x: ?i32) ?i32 { return x; }'
zig build -p "$work/stage" "$@"
test -s "$work/stage/lib/my_extension.so"
probe 'fn probe(x: ?z.sql.Bytea, id: z.sql.Uuid) ?z.sql.Uuid { return if (x != null) id else null; }'
zig build -p "$work/stage" "$@"
# Instantiate every supported encoder and owned/borrowed SPI reads externally.
probe 'fn probe(x: ?i32) !?i32 { return x; }
fn nothing() void {}
fn fallibleNothing() !void {}
fn readLabel() ![]const u8 {
  const s = try z.spi.connect();
  defer z.spi.finish();
  var rows = try s.query("SELECT 1::text", .{});
  defer rows.deinit();
  if (!rows.next()) return error.NoRows;
  _ = try rows.getBorrowed([]const u8, 1);
  return try rows.get([]const u8, 1);
}
comptime {
  z.sql.function("plain_void", nothing);
  z.sql.function("fallible_void", fallibleNothing);
  z.sql.function("read_label", readLabel);
  for (.{ .{bool, "bool"}, .{i16, "i16"}, .{i32, "i32"}, .{i64, "i64"}, .{f32, "f32"}, .{f64, "f64"}, .{[]const u8, "text"}, .{z.sql.Bytea, "bytea"}, .{z.sql.Uuid, "uuid"}, .{z.sql.Oid, "oid"}, .{z.sql.Char, "char"}, .{z.sql.Name, "name"}, .{z.sql.CString, "cstring"} }) |entry| {
    const T = entry[0];
    const W = struct {
      fn required(x: T) T { return x; }
      fn optional(_: z.pg.FunctionCallInfo, x: ?T) !?T { return x; }
    };
    z.sql.function("required_" ++ entry[1], W.required);
    z.sql.function("optional_" ++ entry[1], W.optional);
  }
}'
zig build -p "$work/stage" "$@"
reject() {
	local source=$1 diagnostic=$2
	shift 2
	probe "$source"
	if zig build -p "$work/stage" "$@" >"$work/log" 2>&1; then
		printf 'unexpected successful build: %s\n' "$source" >&2
		exit 1
	fi
	if ! grep -F "$diagnostic" "$work/log"; then
		printf 'missing expected diagnostic: %s\n' "$diagnostic" >&2
		grep -F 'error:' "$work/log" >&2 || true
		return 1
	fi
}
for typ in u8 u16 u32 u64 usize isize z.pg.Datum '[:0]const u8' '[]u8' '?u32' '??i32' '?void' void; do
	reject "fn probe(_: z.pg.FunctionCallInfo, _: $typ) i32 { return 1; }" \
		'pgzx.sql: argument 1 has no SQL type' "$@"
done
reject 'fn probe() u32 { return 1; }' 'pgzx.sql: result has no SQL type' "$@"
reject 'fn probe() !u32 { return 1; }' 'pgzx.sql: result has no SQL type' "$@"
reject 'fn probe(_: i32, _: z.pg.FunctionCallInfo, _: u32) i32 { return 1; }' \
	'pgzx.sql: argument 2 has no SQL type' "$@"
reject 'fn probe(_: z.pg.FunctionCallInfo, _: anytype) i32 { return 1; }' \
	'pgzx.sql: argument 1 has no SQL type: unresolved parameter' "$@"
reject 'fn probe(_: z.pg.FunctionCallInfo, _: z.pg.FunctionCallInfo) i32 { return 1; }' \
	'pgzx.sql: argument 1: repeated FunctionCallInfo' "$@"
reject 'extern fn probe(...) i32;' 'pgzx.sql: argument 1 has no SQL type: varargs' "$@"
printf 'SQL API compile contract passed\n'
