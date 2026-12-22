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

# Compile every SQL-2 entry point from an external extension, including a nullable
# whole array; the body calls public methods so they cannot be hidden by registration.
# shellcheck disable=SC2016 # PostgreSQL positional parameters are literal source text.
new_api_source='
const IntArray = z.sql.Array(i32);
const SetRow = struct { n: i32, label: ?[]const u8 };
const PlanParams = struct { values: ?IntArray };

fn probe(value: ?IntArray) ?IntArray { return value; }

fn externalJsonb(value: ?z.sql.Jsonb) !?z.sql.Jsonb {
	const parsed = try z.sql.Jsonb.parse("{\"answer\":42}");
	_ = try parsed.toText();
	_ = try parsed.copy();
	return value;
}

fn externalNumeric(value: ?z.sql.Numeric) !?z.sql.Numeric {
	const parsed = try z.sql.Numeric.parse("9007199254740993.0100");
	_ = try parsed.toText();
	_ = try parsed.copy();
	return value;
}

fn externalDate(value: z.sql.Date) !z.sql.Date {
	_ = value;
	const parsed = try z.sql.Date.parse("2000-01-01");
	_ = try parsed.toText();
	return z.sql.Date.fromDatum(try parsed.toDatum());
}

fn externalTime(value: z.sql.Time) !z.sql.Time {
	_ = value;
	const parsed = try z.sql.Time.parse("24:00:00");
	_ = try parsed.toText();
	return z.sql.Time.fromDatum(try parsed.toDatum());
}

fn externalTimestamp(value: z.sql.Timestamp) !z.sql.Timestamp {
	_ = value;
	const parsed = try z.sql.Timestamp.parse("2000-01-01 00:00:00");
	_ = try parsed.toText();
	return z.sql.Timestamp.fromDatum(try parsed.toDatum());
}

fn externalTimestampTz(value: z.sql.TimestampTz) !z.sql.TimestampTz {
	_ = value;
	const parsed = try z.sql.TimestampTz.parse("2000-01-01 00:00:00+00");
	_ = try parsed.toText();
	return z.sql.TimestampTz.fromDatum(try parsed.toDatum());
}

fn externalArray(value: ?IntArray) !?IntArray {
	const checked = try IntArray.init(&.{ 2 }, &.{ 0 }, &.{ 1, null });
	const element: IntArray.Element = 1;
	_ = checked;
	_ = element;
	return if (value) |v| try v.copy() else null;
}

fn externalPlanApi() !void {
	const session = try z.spi.connect();
	defer z.spi.finish();
	var direct = try session.queryTyped(i32, "SELECT 1", .{});
	defer direct.deinit();
	var plan = try session.prepare(PlanParams, "SELECT cardinality($1::integer[])");
	defer plan.close() catch {};
	const plan_pointer: *z.spi.Plan(PlanParams) = &plan;
	_ = plan_pointer;
	{
		var rows = try plan.query(.{ .values = null }, .{ .read_only = true, .limit = 1 });
		defer rows.deinit();
	}
	{
		var rows = try plan.queryTyped(?i32, .{ .values = null }, .{});
		defer rows.deinit();
	}
	_ = try plan.exec(.{ .values = null }, .{});
	var cursor = try plan.cursor(.{ .values = null }, .{});
	defer cursor.close() catch {};
	const cursor_pointer: *z.spi.Cursor = &cursor;
	_ = cursor_pointer;
	var batch = try cursor.fetch(1);
	defer batch.deinit();
	_ = try session.convProcessed(i32, 0, 1);
}

fn externalSeries(out: *z.sql.SetOf(i32), n: ?i32) !void {
	var i: i32 = 0;
	while (i < (n orelse 0)) : (i += 1) try out.put(i);
}

fn externalRows(out: *z.sql.SetOf(SetRow)) !void {
	try out.put(.{ .n = 1, .label = "external" });
}

fn externalStep(state: ?i64, value: ?i32) ?i64 {
	return if (value) |n| (state orelse 0) + n else state;
}

fn externalFinal(state: ?i64) ?i64 {
	return state;
}

fn externalTrigger(trigger: *z.sql.Trigger) !z.sql.TriggerAction {
	_ = trigger.event;
	_ = trigger.timing;
	_ = trigger.level;
	_ = try trigger.old(?i32, 1);
	const value = try trigger.new(?i32, 1);
	try trigger.setNew(1, value);
	return .proceed;
}

comptime {
	z.sql.function("external_jsonb", externalJsonb);
	z.sql.function("external_numeric", externalNumeric);
	z.sql.function("external_date", externalDate);
	z.sql.function("external_time", externalTime);
	z.sql.function("external_timestamp", externalTimestamp);
	z.sql.function("external_timestamptz", externalTimestampTz);
	z.sql.function("external_array", externalArray);
	z.sql.function("external_plan_api", externalPlanApi);
	z.sql.setFunction("external_series", externalSeries);
	z.sql.setFunction("external_rows", externalRows);
	z.sql.aggregate("external_step", externalStep, "external_final", externalFinal);
	z.sql.trigger("external_trigger", externalTrigger);
}
'
probe "$new_api_source"
zig build -p "$work/stage" "$@"
test -s "$work/stage/lib/my_extension.so"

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

reject '
const Bad = z.sql.Array(?i32);
fn probe(_: i32) i32 { return 1; }
comptime { _ = @sizeOf(Bad); }
' 'sql.Array element must not be optional; elements already contain SQL NULLs' "$@"
reject '
fn probe(_: i32) i32 { return 1; }
fn step(state: i32, _: i32) i32 { return state; }
fn final(_: i64) i64 { return 1; }
comptime { z.sql.aggregate("step", step, "final", final); }
' 'pgzx.sql: aggregate transition and final state types must match' "$@"
reject '
fn probe(_: i32) i32 { return 1; }
fn set(_: *z.sql.SetOf(i32)) i32 { return 1; }
comptime { z.sql.setFunction("set", set); }
' 'pgzx.sql: set callback must return void or !void' "$@"
reject '
fn probe(_: i32) i32 { return 1; }
fn trigger(_: *z.sql.Trigger, _: i32) z.sql.TriggerAction { return .proceed; }
comptime { z.sql.trigger("trigger", trigger); }
' 'pgzx.sql: trigger callback requires exactly one *sql.Trigger parameter' "$@"
printf 'SQL API compile contract passed\n'
