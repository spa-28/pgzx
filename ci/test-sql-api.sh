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
# Durable SQL-3 named/native and DDL guards; keep the SQL-1/2 probes above intact.
reject '
const Bad = z.sql.Enum(.{ .name="mood" }, enum {ok});
fn probe(_: Bad) i32 { return 1; }
' 'identity requires exactly one schema or extension qualifier' "$@"
reject '
const Bad = z.sql.Enum(.{ .schema="a", .name="mood" }, enum {@"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"});
fn probe(_: Bad) i32 { return 1; }
' 'identifier must be nonempty' "$@"
reject '
const Bad = z.sql.Composite(.{ .schema="a", .name="row" }, struct { bad:u32 });
fn probe(_: Bad) i32 { return 1; }
' 'unsupported sql.Composite field: bad' "$@"
reject '
const A = z.sql.Enum(.{ .schema="a", .name="mood" }, enum {ok});
const B = z.sql.Enum(.{ .schema="b", .name="mood" }, enum {ok});
fn probe(_: i32) i32 { return 1; }
fn step(s:A, _:i32) A {return s;}
fn final(s:B) B {return s;}
comptime {z.sql.aggregate("s",step,"f",final);}
' 'aggregate transition and final state types must match' "$@"

ddl_prefix='
const d = z.sql.ddl;
fn probe(x:i32) i32 {return x;}
fn other(x:i32) i64 {return x;}
fn step(s:i64, x:i32) i64 {return s+x;}
fn final(s:i64) i64 {return s;}
fn empty(s:i64) i64 {return s;}
const E = z.sql.Enum(.{.extension="demo",.name="mood"},enum {ok});
const C = struct {pub const Value=i32; pub const storage:z.sql.StorageLayout=.{.length=4,.alignment=.int};};
const Alias = z.sql.Custom(.{.schema="pg_catalog",.name="int4"},C);
const AliasArray = z.sql.Custom(.{.schema="pg_catalog",.name="_int4"},C);
fn alias(x:Alias) Alias {return x;}
fn namedArray(x:z.sql.Array(Alias)) z.sql.Array(Alias) {return x;}
fn exactArray(x:AliasArray) AliasArray {return x;}
const Foreign=z.sql.Enum(.{.extension="other",.name="mood"},enum {ok});
const Qualified=z.sql.Enum(.{.schema="dep",.name="mood"},enum {ok});
const R=z.sql.Composite(E.identity,struct {n:i32});
const B=z.sql.Custom(E.identity,C);
const Nested=z.sql.Composite(.{.extension="demo",.name="nested"},struct {moods:z.sql.Array(R)});
const Fixed=z.sql.Composite(Qualified.identity,struct {n:i32});
const Box=z.sql.Composite(.{.extension="demo",.name="box"},struct {v:Qualified});
fn wrongBox(_:z.sql.Composite(Box.identity,struct {v:Fixed})) i32 {return 1;}
const WrongRow=z.sql.Composite(R.identity,struct {n:i64});
const WrongNested=z.sql.Composite(Nested.identity,struct {moods:z.sql.Array(WrongRow)});
const WrongStorage=z.sql.Custom(B.identity,struct {pub const Value=i32; pub const storage:z.sql.StorageLayout=.{.length=4,.alignment=.double};});
fn wrongNested(_:WrongNested) i32 {return 1;}
fn wrongColumn(_: *z.sql.SetOf(struct {v:z.sql.Array(WrongStorage)})) !void {}
fn rowArg(_: ?R) i32 {return 1;}
fn enumResult() ?E {return null;}
fn rows(_: *z.sql.SetOf(z.sql.Array(R))) !void {}
fn rowStep(s:?R, _:i32) ?R {return s;}
fn rowFinal(s:?R) ?R {return s;}
fn foreign(x:Foreign) Foreign {return x;}
fn qualified(x:Qualified) Qualified {return x;}
'
for entry in \
	'.{d.function("f","a",probe,.{}),d.function("f","b",other,.{})}|duplicate SQL overload' \
	'.{d.function("f","a",probe,.{}),d.function("g","a",other,.{})}|duplicate callback symbol' \
	'.{d.define(E),d.define(E)}|duplicate or conflicting type' \
	'.{d.define(E),d.function("f","a",rowArg,.{})}|type category mismatch' \
	'.{d.function("f","a",enumResult,.{}),d.define(R)}|type category mismatch' \
	'.{d.base(B,"b_in","b_out"),d.function("f","a",enumResult,.{})}|type category mismatch' \
	'.{d.define(Nested),d.define(E)}|type category mismatch' \
	'.{d.define(E),d.setFunction("f","a",rows,.{})}|type category mismatch' \
	'.{d.define(E),d.aggregate("agg","s",rowStep,"f",rowFinal,.{})}|type category mismatch' \
	'.{d.define(Fixed),d.function("f","a",qualified,.{})}|type category mismatch' \
	'.{d.define(R),d.define(Nested),d.function("f","a",wrongNested,.{})}|composite layout mismatch' \
	'.{d.define(Box),d.function("f","a",wrongBox,.{})}|composite layout mismatch' \
	'.{d.define(z.sql.Composite(R.identity,struct {other:i32})),d.function("f","a",rowArg,.{})}|composite layout mismatch' \
	'.{d.define(z.sql.Enum(E.identity,enum {sad})),d.function("f","a",enumResult,.{})}|enum label mismatch' \
	'.{d.base(B,"b_in","b_out"),d.setFunction("f","a",wrongColumn,.{})}|base storage mismatch' \
	'.{d.function("f","bad-symbol",probe,.{})}|callback symbol must be a C identifier' \
	'.{d.function("f","a",probe,.{}),d.function("f","b",alias,.{})}|duplicate SQL overload' \
	'.{d.function("f","a",namedArray,.{}),d.function("f","b",exactArray,.{})}|duplicate SQL overload' \
	'.{d.aggregate("sum","s",empty,"f",final,.{.step=.{.strict=true}})}|STRICT aggregate without initial requires a first input matching its state type' \
	'.{d.aggregate("sum","s",step,"f",final,.{.step=.{.strict=true}})}|STRICT aggregate without initial requires a first input matching its state type' \
	'.{d.define(z.sql.Enum(.{.extension="demo",.name="label"},enum {@"MODULE_PATHNAME"}))}|unsafe extension substitution' \
	'.{d.function("f","a",foreign,.{})}|foreign extension requires explicit dependency' \
	'.{d.requires("other","dep"),d.function("f","a",foreign,.{}),d.function("f","b",qualified,.{})}|duplicate SQL overload'; do
	reject "$ddl_prefix comptime {_ = d.render(\"demo\",${entry%|*});}" "${entry#*|}" "$@"
done
# Distinct scalar/array inputs and explicit foreign/schema references remain valid.
probe "$ddl_prefix comptime {_ = d.render(\"demo\",.{d.requires(\"other\",\"dep\"),d.function(\"foreign\",\"a\",foreign,.{}),d.function(\"qualified\",\"b\",qualified,.{}),d.function(\"f\",\"c\",probe,.{}),d.function(\"f\",\"e\",namedArray,.{}),d.aggregate(\"sum\",\"s\",step,\"r\",final,.{.initial=\"0\",.step=.{.strict=true}})});}"
zig build -p "$work/stage" "$@"
# All four codec hooks are instantiated through native registration, not just reflected.
for hook in parse format encode decode; do
	parse='pub fn parse(_:[]const u8) !i32 {return 1;}'
	format='pub fn format(_:i32) ![:0]const u8 {return "1";}'
	encode='pub fn encode(_:i32) ![]const u8 {return "1234";}'
	decode='pub fn decode(_:[]const u8) !i32 {return 1;}'
	diagnostic="expected type 'u32'"
	case $hook in
		parse) parse='pub fn parse(_:u32) !i32 {return 1;}' ;;
		format)
			format='pub fn format(_:i32) !i32 {return 1;}'
			diagnostic="expected type '[:0]const u8'"
			;;
		encode)
			encode='pub fn encode(_:i32) !i32 {return 1;}'
			diagnostic="type 'i32' does not support field access"
			;;
		decode) decode='pub fn decode(_:u32) !i32 {return 1;}' ;;
	esac
	reject "const C=struct {pub const Value=i32; pub const storage:z.sql.StorageLayout=.{.length=4,.alignment=.int}; $parse $format $encode $decode};
const T=z.sql.Custom(.{.schema=\"a\",.name=\"token\"},C);
fn probe(x:T) T {return x;}
comptime {z.sql.baseType(T,\"input\",\"output\");}" "$diagnostic" "$@"
done
printf 'SQL API compile contract passed\n'
