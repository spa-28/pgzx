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
# shellcheck source=/dev/null
source "$root/ci/stage-sdk.sh"
stage_sdk "$work"
: "${module_subdir:?stage_sdk must set the module directory}"
ln -s "$root" "$work/pgzx"
mkdir "$work/app"
cp -R "$root/nix/templates/init/"{build.zig,build.zig.zon,extension,src} "$work/app/"
sed -i 's|\.url = .*|.path = "../pgzx",|' "$work/app/build.zig.zon"
cd "$work/app"
probe() {
	printf '%s\n' 'const z = @import("pgzx");' 'comptime { z.PG_MODULE_MAGIC(); z.sql.function("probe", probe); }' "$1" >src/main.zig
}
# SavedPlan external positive contract (also usable as a focused compiler probe).
# shellcheck disable=SC2016 # PostgreSQL positional parameters are literal source text.
probe '
const SavedParams = struct { n: i32 };
fn retained(session: z.spi.Session) !z.spi.SavedPlan(SavedParams) {
  var local = try session.prepare(SavedParams, "SELECT $1::integer");
  defer local.close() catch {};
  return local.keep();
}
fn probe() !void {
  var saved = blk: {
    const session = try z.spi.connect();
    defer z.spi.finish();
    break :blk try retained(session);
  };
  defer saved.close() catch {};
  const public_type: *z.spi.SavedPlan(SavedParams) = &saved;
  _ = public_type;
  {
    const session = try z.spi.connect();
    defer z.spi.finish();
    { var rows = try saved.query(session, .{ .n = 1 }, .{ .read_only = true, .limit = 1 }); defer rows.deinit(); }
    { var rows = try saved.queryTyped(session, i32, .{ .n = 2 }, .{}); defer rows.deinit(); _ = try rows.next(); }
    _ = try saved.exec(session, .{ .n = 3 }, .{});
    var cursor = try saved.cursor(session, .{ .n = 4 }, .{ .read_only = true, .limit = 1 });
    defer cursor.close() catch {};
    var batch = try cursor.fetch(1);
    defer batch.deinit();
  }
  try saved.close();
}'
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"
# End SavedPlan external positive contract.

# Scroll external positive contract.
# shellcheck disable=SC2016 # PostgreSQL positional parameters are literal source text.
probe '
const ScrollParams = struct { n: i32 };
fn probe() !void {
  const session = try z.spi.connect();
  defer z.spi.finish();
  var plan: z.spi.ScrollPlan(ScrollParams) = try session.prepareScroll(ScrollParams, "SELECT i FROM generate_series(1,$1) i ORDER BY i");
  defer plan.close() catch {};
  const options: z.spi.ScrollCursorOptions = .{ .read_only = true };
  var cursor: z.spi.ScrollCursor = try plan.cursor(.{ .n = 4 }, options);
  defer cursor.close() catch {};
  const direction: z.spi.CursorDirection = .{ .backward = 2 };
  _ = try cursor.move(.{ .absolute = 3 });
  var batch = (try cursor.fetch(direction)).typed(i32);
  defer batch.deinit();
  _ = try batch.next();
  var saved: z.spi.SavedScrollPlan(ScrollParams) = try plan.keep();
  defer saved.close() catch {};
  var retained = try saved.cursor(session, .{ .n = 2 }, options);
  defer retained.close() catch {};
  _ = try retained.move(.forward_all);
  var all = try retained.fetch(.backward_all);
  defer all.deinit();
  try saved.close();
  try retained.close();
  try cursor.close();
  try plan.close();
}'
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"
# End Scroll external positive contract.

probe 'fn probe(x: ?i32) ?i32 { return x; }'
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"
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
const TransitionRow = struct { n: i32, s: ?[]const u8 };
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

const StreamState = struct {
	remaining: i32,
	pub fn next(self: *@This()) !z.sql.StreamStep(?i32) {
		if (self.remaining <= 0) return .done;
		self.remaining -= 1;
		return .{ .row = if (self.remaining == 1) null else self.remaining };
	}
	pub fn deinit(self: *@This()) void { self.remaining = 0; }
};
fn externalStream(_: z.pg.FunctionCallInfo, n: ?i32) !StreamState {
	return .{ .remaining = n orelse 0 };
}
const StreamRows = struct {
	emitted: bool = false,
	pub fn next(self: *@This()) z.sql.StreamStep(SetRow) {
		if (self.emitted) return .done;
		self.emitted = true;
		return .{ .row = .{ .n = 1, .label = "external stream" } };
	}
};
fn externalStreamRows() StreamRows { return .{}; }

fn externalStep(state: ?i64, value: ?i32) ?i64 {
	return if (value) |n| (state orelse 0) + n else state;
}

fn externalFinal(state: ?i64) ?i64 {
	return state;
}

fn movingStep(s:i32,x:i32) i32 {return s+x;}
fn movingFinal(s:?i32) ?i32 {return s;}
fn movingNullableStep(s:?i32,x:?i32) ?i32 {return if(x) |n| (s orelse 0)+n else s;}
fn movingInverse(s:i32,x:i32,_:z.pg.FunctionCallInfo) !z.sql.Inverse(i32) {
	return if(x==2) .restart else .{.applied=s-x};
}
fn wideMovingStep(s:?i64,x:i32) !i64 {return (s orelse 0)+x;}
fn wideMovingInverse(s:i64,x:i32) z.sql.Inverse(i64) {return .{.applied=s-x};}
fn wideMovingFinal(s:?i64) ?i32 {return if(s) |n| @intCast(n) else null;}
fn movingCombine(a:i32,b:i32) i32 {return a+b;}
const WindowTotal=struct {n:i64=0,count:usize=0};
const WindowManaged=z.sql.AggregateState(WindowTotal);
fn managedEnter(s:*WindowManaged,x:?i32,_:z.pg.FunctionCallInfo) !void {
    if(s.value==null) s.value=.{};
    if(x) |n| {s.value.?.n+=n;s.value.?.count+=1;}
}
fn managedLeave(_:z.pg.FunctionCallInfo,s:*WindowManaged,x:?i32) !z.sql.Inverse(void) {
    if(x) |n| {if(n==2) return .restart;s.value.?.n-=n;s.value.?.count-=1;}
    return .applied;
}
fn managedTotal(s:?*const WindowTotal,_:z.pg.FunctionCallInfo) !?i64 {
    const v=s orelse return null;
    return if(v.count==0) null else v.n;
}
fn sqlMovingTotal(s:?i32) ?i64 {return if(s) |n| n else null;}

fn externalTrigger(trigger: *z.sql.Trigger) !z.sql.TriggerAction {
	_ = trigger.event;
	_ = trigger.timing;
	_ = trigger.level;
	_ = try trigger.old(?i32, 1);
	const value = try trigger.new(?i32, 1);
	try trigger.setNew(1, value);
	return .proceed;
}

fn externalScan(t: *z.sql.Trigger) !z.sql.TriggerAction {
	const old_name: ?[]const u8 = t.oldTableName();
	const new_name: ?[]const u8 = t.newTableName();
	_ = old_name;
	_ = new_name;
	const tables: z.sql.Trigger.TransitionTables = try t.connectTransitions();
	defer z.spi.finish();
	const session: z.spi.Session = tables.session;
	_ = session;
	{
		var rows: z.spi.RowsOf(TransitionRow) = try tables.oldRows(TransitionRow);
		defer rows.deinit();
		_ = try rows.next();
	}
	{
		var rows: z.spi.RowsOf(TransitionRow) = try tables.newRows(TransitionRow);
		defer rows.deinit();
		_ = try rows.next();
	}
	return .proceed;
}

comptime {
	z.sql.trigger("external_scan", externalScan);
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
	z.sql.streamFunction("external_stream", externalStream);
	z.sql.ddl.register(.{z.sql.ddl.streamFunction("stream_rows", "external_stream_rows", externalStreamRows, .{})});
	z.sql.aggregate("external_step", externalStep, "external_final", externalFinal);
	z.sql.movingAggregate(.{
		.plain=.{.step=.{.symbol="win_s",.func=movingStep},.final=.{.symbol="win_f",.func=movingFinal}},
		.moving=.{.step=.{.symbol="win_ms",.func=movingStep},.inverse=.{.symbol="win_mi",.func=movingInverse}},
	});
	z.sql.movingAggregate(.{
		.plain=.{.step=.{.symbol="nullable_s",.func=movingNullableStep},.final=.{.symbol="nullable_f",.func=movingFinal}},
		.moving=.{.step=.{.symbol="nullable_ms",.func=movingStep},.inverse=.{.symbol="nullable_mi",.func=movingInverse},.final=.{.symbol="nullable_mf",.func=movingFinal}},
	});
	z.sql.movingAggregate(.{
		.plain=.{.step=.{.symbol="wide_s",.func=movingStep},.combine=.{.symbol="wide_c",.func=movingCombine},.final=.{.symbol="wide_f",.func=movingFinal}},
		.moving=.{.step=.{.symbol="wide_ms",.func=wideMovingStep},.inverse=.{.symbol="wide_mi",.func=wideMovingInverse},.final=.{.symbol="wide_mf",.func=wideMovingFinal}},
	});
	z.sql.movingAggregate(.{
            .plain=.{.step=.{.symbol="sm_s",.func=externalStep},.final=.{.symbol="sm_f",.func=externalFinal}},
            .moving=.{.step=.{.symbol="sm_ms",.func=managedEnter},.inverse=.{.symbol="sm_mi",.func=managedLeave},.final=.{.symbol="sm_mf",.func=managedTotal}},
        });
        z.sql.movingAggregate(.{
            .plain=.{.step=.{.symbol="mm_s",.func=managedEnter},.final=.{.symbol="mm_f",.func=managedTotal}},
            .moving=.{.step=.{.symbol="mm_ms",.func=managedEnter},.inverse=.{.symbol="mm_mi",.func=managedLeave},.final=.{.symbol="mm_mf",.func=managedTotal}},
        });
        z.sql.movingAggregate(.{
            .plain=.{.step=.{.symbol="ms_s",.func=managedEnter},.final=.{.symbol="ms_f",.func=managedTotal}},
            .moving=.{.step=.{.symbol="ms_ms",.func=movingStep},.inverse=.{.symbol="ms_mi",.func=movingInverse},.final=.{.symbol="ms_mf",.func=sqlMovingTotal}},
        });
        z.sql.trigger("external_trigger", externalTrigger);
}
'
probe "$new_api_source"
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"

# A separate external consumer instantiates every event metadata method.
probe 'fn probe(x:i32) i32 {return x;}
fn event(e:*const z.sql.EventTrigger) !void {
  _=e.tag; _=e.command_tag; _=e.parse_tree;
  const s=try z.spi.connect(); defer z.spi.finish();
  switch(e.event) {
    .ddl_command_start,.login=>{},
    .ddl_command_end=>{var rows=try e.commands(s);defer rows.deinit();while(try rows.next()) |c| {_=c.classid;_=c.objid;_=c.objsubid;_=c.command_tag;_=c.object_type;_=c.schema_name;_=c.object_identity;_=c.in_extension;}},
    .sql_drop=>{var rows=try e.droppedObjects(s);defer rows.deinit();while(try rows.next()) |o| {_=o.classid;_=o.objid;_=o.objsubid;_=o.original;_=o.normal;_=o.is_temporary;_=o.object_type;_=o.schema_name;_=o.object_name;_=o.object_identity;_=o.address_names;_=o.address_args;}},
    .table_rewrite=>{const r=try e.rewrite(s);_=r.table_oid;_=r.reasons;_=r.has(.alter_persistence);_=r.has(.default_val);_=r.has(.column_rewrite);_=r.has(.access_method);},
  }
}
fn infallible(_: *const z.sql.EventTrigger) void {}
fn explicit(_: *const z.sql.EventTrigger) error{Failed}!void {}
comptime {z.sql.eventTrigger("event",event);z.sql.eventTrigger("infallible",infallible);z.sql.eventTrigger("explicit",explicit);}
'
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"

rejected=0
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
		printf 'Full compiler output:\n' >&2
		grep -F '' "$work/log" >&2 || true
		return 1
	fi
	rejected=$((rejected + 1))
}
# SavedPlan external negative contract: exported bodies must reach the methods.
for typ in u32 '[]u8' '??i32'; do
	reject "fn probe() !void {
    const session = try z.spi.connect(); defer z.spi.finish();
    var saved: z.spi.SavedPlan(struct { n: $typ }) = undefined;
    _ = try saved.exec(session, undefined, .{});
  }" 'unsupported SPI parameter:' "$@"
done
reject 'fn probe() !void {
  const session = try z.spi.connect(); defer z.spi.finish();
  var local = try session.prepare(struct { n: i32 }, "SELECT 1");
  var saved = try local.keep(); defer saved.close() catch {};
  _ = try saved.exec(session, .{ .wrong = @as(i32, 1) }, .{});
}' "no field named 'wrong'" "$@"
reject 'fn probe() !void {
  const session = try z.spi.connect(); defer z.spi.finish();
  var local = try session.prepare(struct { n: i32 }, "SELECT 1");
  var saved = try local.keep(); defer saved.close() catch {};
  _ = try saved.query(.{ .n = 1 }, .{});
}' 'expected 3 argument(s), found 2' "$@"
reject 'fn probe() !void {
  const session = try z.spi.connect(); defer z.spi.finish();
  var local = try session.prepare(struct { n: i32 }, "SELECT 1");
  var saved = try local.keep(); defer saved.close() catch {};
  _ = try saved.cursor(@as(i32, 1), .{ .n = 1 }, .{});
}' "found 'i32'" "$@"
# End SavedPlan external negative contract.

# Scroll external negative contract.
reject 'fn probe() !void {
  const session = try z.spi.connect(); defer z.spi.finish();
  var plan = try session.prepare(struct {}, "SELECT 1"); defer plan.close() catch {};
  var ordinary = try plan.cursor(.{}, .{}); defer ordinary.close() catch {};
  _ = try ordinary.fetch(.backward_all);
}' "type 'i64' has no members" "$@"
reject 'fn probe() !void {
  const session = try z.spi.connect(); defer z.spi.finish();
  var plan = try session.prepare(struct {}, "SELECT 1"); defer plan.close() catch {};
  var ordinary = try plan.cursor(.{}, .{}); defer ordinary.close() catch {};
  _ = try ordinary.move(.{ .backward = 1 });
}' "no field or member function named 'move'" "$@"
for method in fetch move; do
	reject "fn probe() !void {
    const session = try z.spi.connect(); defer z.spi.finish();
    var plan = try session.prepareScroll(struct {}, \"SELECT 1\"); defer plan.close() catch {};
    var scroll = try plan.cursor(.{}, .{}); defer scroll.close() catch {};
    _ = try scroll.$method(1);
  }" "expected type 'pgzx.spi.CursorDirection'" "$@"
	reject "fn probe() !void {
    const session = try z.spi.connect(); defer z.spi.finish();
    var plan = try session.prepareScroll(struct {}, \"SELECT 1\"); defer plan.close() catch {};
    var scroll = try plan.cursor(.{}, .{}); defer scroll.close() catch {};
    _ = try scroll.$method(.{ .backward = -1 });
  }" "type 'u64' cannot represent integer value '-1'" "$@"
done
for saved in false true; do
	opener='var owner = try plan.keep(); defer owner.close() catch {};'
	receiver='owner.cursor(session, '
	if [[ $saved == false ]]; then
		opener=''
		receiver='plan.cursor('
	fi
	for entry in \
		'.{ .wrong = @as(i32, 1) }, .{})|no field named '\''wrong'\''' \
		'.{ .n = true }, .{})|expected type '\''i32'\''' \
		'.{ .n = 1 }, .{ .limit = 1 })|no field named '\''limit'\'''; do
		reject "fn probe() !void {
      const session = try z.spi.connect(); defer z.spi.finish();
      var plan = try session.prepareScroll(struct { n: i32 }, \"SELECT 1\"); defer plan.close() catch {};
      $opener
      _ = try $receiver${entry%%|*};
    }" "${entry#*|}" "$@"
	done
done
reject 'fn probe() !void {
  const session = try z.spi.connect(); defer z.spi.finish();
  var plan = try session.prepareScroll(struct { n: i32 }, "SELECT 1"); defer plan.close() catch {};
  var saved = try plan.keep(); defer saved.close() catch {};
  _ = try saved.cursor(.{ .n = 1 }, .{});
}' 'expected 3 argument(s), found 2' "$@"
# End Scroll external negative contract.

# Hold external contract.
# shellcheck disable=SC2016 # Literal SQL parameter.
hold_source='fn probe() !void {
  const s = try z.spi.connect(); defer z.spi.finish();
  var forward: z.spi.HoldCursor = try s.openHold(struct { n: i32 }, "SELECT $1", .{ .n = 1 });
  defer forward.close(s) catch {};
  var scroll: z.spi.HoldScrollCursor = try s.openHoldScroll(struct {}, "SELECT 2", .{});
  defer scroll.close(s) catch {};'
probe "$hold_source
  var first = (try forward.fetch(s, 1)).typed(i32); defer first.deinit();
  _ = try first.next();
  const moved: u64 = try scroll.move(s, .forward_all);
  var rows = (try scroll.fetch(s, .{ .backward = moved })).typed(i32);
  defer rows.deinit();
  _ = try rows.next();
  try scroll.close(s);
  try forward.close(s);
}"
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"
reject "$hold_source _ = try forward.fetch(s, .backward_all); }" "type 'i64' has no members" "$@"
reject "$hold_source _ = try forward.move(s, .forward_all); }" "no field or member function named 'move'" "$@"
reject "$hold_source _ = try scroll.fetch(s, 1); }" "expected type 'pgzx.spi.CursorDirection'" "$@"
reject "$hold_source _ = try scroll.move(.forward_all); }" 'expected 2 argument(s), found 1' "$@"
reject "$hold_source try forward.close(); }" 'expected 1 argument(s), found 0' "$@"
reject "$hold_source _ = try s.openHold(struct { n: i32 }, \"SELECT \$1\", .{ .n = true }); }" "expected type 'i32'" "$@"
# End Hold external contract.

# Transition row validation must run inside an exported callback, not just metadata.
for side in oldRows newRows; do
	for entry in \
		'void|pgzx.sql: transition row cannot be void' \
		'u32|pgzx.sql: transition row must be a scalar or named row struct' \
		'@TypeOf(.{@as(i32,1)})|pgzx.sql: transition row must be a scalar or named row struct' \
		'struct {comptime count:i32=1}|pgzx.sql: invalid transition field: count' \
		'struct {value:void}|pgzx.sql: invalid transition field: value' \
		'struct {value:u32}|pgzx.sql: unsupported transition field: value'; do
		reject "fn probe(x:i32) i32 {return x;}
fn scan(t:*z.sql.Trigger) !z.sql.TriggerAction {
  const tables=try t.connectTransitions(); defer z.spi.finish();
  var rows=try tables.$side(${entry%|*}); defer rows.deinit();
  _=try rows.next(); return .proceed;
}
comptime {z.sql.trigger(\"external_bad_scan\",scan);}" "${entry#*|}" "$@"
	done
done
# Event callbacks are concrete, read-only and never scalar SQL values.
reject 'fn probe(x:i32) i32 {return x;} comptime {z.sql.eventTrigger("bad",1);}' 'event trigger requires a function callback' "$@"
reject 'fn probe(x:i32) i32 {return x;} fn bad(_: *const z.sql.EventTrigger) void {} const ptr=&bad; comptime {z.sql.eventTrigger("bad",ptr);}' 'event trigger requires a function callback' "$@"
for shape in \
	'fn bad() void {}' \
	'fn bad(_: *z.sql.EventTrigger) void {}' \
	'fn bad(_: z.sql.EventTrigger) void {}' \
	'fn bad(_: *const z.sql.EventTrigger,_:i32) void {}' \
	'fn bad(_: z.pg.FunctionCallInfo,_: *const z.sql.EventTrigger) void {}' \
	'fn bad(_:anytype) void {}' \
	'fn bad(comptime _: *const z.sql.EventTrigger) void {}' \
	'extern fn bad(...) void;'; do
	reject "fn probe(x:i32) i32 {return x;} $shape comptime {z.sql.eventTrigger(\"bad\",bad);}" 'event trigger callback requires exactly one *const sql.EventTrigger parameter' "$@"
done
for result in 'i32' '!i32' '?void' 'z.sql.TriggerAction' 'noreturn'; do
	reject "fn probe(x:i32) i32 {return x;} fn bad(_: *const z.sql.EventTrigger) $result {unreachable;} comptime {z.sql.eventTrigger(\"bad\",bad);}" 'event trigger callback must return void or !void' "$@"
done
for typ in 'z.sql.EventTrigger' '*const z.sql.EventTrigger' '*z.sql.EventTrigger'; do
	reject "fn probe(_: $typ) i32 {return 1;}" 'pgzx.sql: argument 1 has no SQL type' "$@"
	reject "fn probe() $typ {unreachable;}" 'pgzx.sql: result has no SQL type' "$@"
done
reject 'fn probe(x:i32) i32 {return x;} fn event(_: *const z.sql.EventTrigger) void {} comptime {z.sql.trigger("bad",event);}' 'trigger callback requires exactly one *sql.Trigger parameter' "$@"

# A bare declaration must eagerly validate signatures, even before its calls
# metadata is referenced by render/register.
reject '
fn probe(x:i32) i32 {return x;}
fn bad(_:i32) i32 {return 1;}
comptime {_ = z.sql.ddl.setFunction("invalid","invalid",bad,.{});}
' 'set callback requires *sql.SetOf(T)' "$@"
reject '
fn probe(x:i32) i32 {return x;}
fn bad(_:i32) i32 {return 1;}
comptime {_ = z.sql.ddl.streamFunction("invalid","invalid",bad,.{});}
' 'stream factory must return a state struct or !State' "$@"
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
fn matched(s:i64, x:i64) i64 {return s+x;}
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
	'.{d.aggregate("sum","s",step,"f",final,.{})}|aggregate step requires optional state or STRICT without initial' \
	'.{d.aggregate("sum","s",matched,"f",final,.{.step=.{.strict=true}})}|aggregate final requires optional state or STRICT without initial' \
	'.{d.aggregate("sum","s",empty,"f",final,.{.step=.{.strict=true}})}|STRICT aggregate without initial requires a first input matching its state type' \
	'.{d.aggregate("sum","s",step,"f",final,.{.step=.{.strict=true}})}|STRICT aggregate without initial requires a first input matching its state type' \
	'.{d.define(z.sql.Enum(.{.extension="demo",.name="label"},enum {@"MODULE_PATHNAME"}))}|unsafe extension substitution' \
	'.{d.function("f","a",foreign,.{})}|foreign extension requires explicit dependency' \
	'.{d.requires("other","dep"),d.function("f","a",foreign,.{}),d.function("f","b",qualified,.{})}|duplicate SQL overload'; do
	reject "$ddl_prefix comptime {_ = d.render(\"demo\",${entry%|*});}" "${entry#*|}" "$@"
done
# Distinct scalar/array inputs and explicit foreign/schema references remain valid.
probe "$ddl_prefix comptime {_ = d.render(\"demo\",.{d.requires(\"other\",\"dep\"),d.function(\"foreign\",\"a\",foreign,.{}),d.function(\"qualified\",\"b\",qualified,.{}),d.function(\"f\",\"c\",probe,.{}),d.function(\"f\",\"e\",namedArray,.{}),d.aggregate(\"sum\",\"s\",step,\"r\",final,.{.initial=\"0\",.step=.{.strict=true}}),d.aggregate(\"matched\",\"ms\",matched,\"mf\",final,.{.step=.{.strict=true},.final=.{.strict=true}})});}"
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
			diagnostic="error union payload 'i32' cannot cast into error union payload '[]const u8'"
			;;
		decode) decode='pub fn decode(_:u32) !i32 {return 1;}' ;;
	esac
	reject "const C=struct {pub const Value=i32; pub const storage:z.sql.StorageLayout=.{.length=4,.alignment=.int}; $parse $format $encode $decode};
const T=z.sql.Custom(.{.schema=\"a\",.name=\"token\"},C);
fn probe(x:T) T {return x;}
comptime {z.sql.baseType(T,\"input\",\"output\");}" "$diagnostic" "$@"
done
# Both streaming entry points reject the same malformed signatures, without
# analyzing factory/next/deinit bodies when only DDL metadata is requested.
stream_prefix='
const d = z.sql.ddl;
fn probe(x:i32) i32 {return x;}
const Good = struct {pub fn next(_: *@This()) z.sql.StreamStep(i32) {return .done;}};
'
for registration in 'z.sql.streamFunction("stream",factory);' '_ = d.render("demo",.{d.streamFunction("stream","stream",factory,.{})});'; do
	for entry in \
		'const factory=1;|expected a function callback' \
		'fn factory() i32 {return 1;}|stream factory must return a state struct or !State' \
		'fn factory(_:u32) Good {return .{};}|argument 1 has no SQL type' \
		'fn factory(_:anytype) Good {return .{};}|argument 1 has no SQL type: unresolved parameter' \
		'fn factory(_:z.pg.FunctionCallInfo,_:z.pg.FunctionCallInfo) Good {return .{};}|repeated FunctionCallInfo' \
		'fn factory() struct {} {return .{};}|stream state requires public next' \
		'const Bad=struct {pub const next=1;}; fn factory() Bad {return .{};}|stream next must be a function' \
		'const Bad=struct {pub fn next(_: *const @This()) z.sql.StreamStep(i32) {return .done;}}; fn factory() Bad {return .{};}|stream next must be concrete next(*State)' \
		'const Bad=struct {pub fn next(_: *@This(),_:i32) z.sql.StreamStep(i32) {return .done;}}; fn factory() Bad {return .{};}|stream next must be concrete next(*State)' \
		'const Bad=struct {pub fn next(_: *@This()) i32 {return 1;}}; fn factory() Bad {return .{};}|stream next must return StreamStep(Row)' \
		'const Bad=struct {pub fn next(_: *@This()) union(enum) {row:i32,done,pub const Row=i32;} {return .done;}}; fn factory() Bad {return .{};}|stream next must return exact StreamStep(Row)' \
		'const Bad=struct {pub fn next(_: *@This()) z.sql.StreamStep(i32) {return .done;} pub fn deinit(_: *@This()) !void {}}; fn factory() Bad {return .{};}|stream deinit must be concrete deinit(*State) void' \
		'const Bad=struct {pub fn next(_: *@This()) z.sql.StreamStep(i32) {return .done;} pub fn deinit(_: *@This(),_:i32) void {}}; fn factory() Bad {return .{};}|stream deinit must be concrete deinit(*State) void' \
		'const Bad=struct {pub fn next(_: *@This()) z.sql.StreamStep(void) {return .done;}}; fn factory() Bad {return .{};}|set element cannot be void' \
		'const Bad=struct {pub fn next(_: *@This()) z.sql.StreamStep(@TypeOf(.{@as(i32,1)})) {return .done;}}; fn factory() Bad {return .{};}|set element must be a scalar or named row struct' \
		'const Bad=struct {pub fn next(_: *@This()) z.sql.StreamStep(struct {bad:u32}) {return .done;}}; fn factory() Bad {return .{};}|set field has no SQL type: bad'; do
		reject "$stream_prefix ${entry%|*} comptime {$registration}" "${entry#*|}" "$@"
	done
done
stream_ddl_prefix="$stream_prefix"'
fn factory(_:i32) Good {return .{};}
fn nullable(_: ?i32) Good {return .{};}
const E=z.sql.Enum(.{.extension="demo",.name="mood"},enum {ok});
const Wrong=z.sql.Enum(E.identity,enum {sad});
const Foreign=z.sql.Enum(.{.extension="other",.name="mood"},enum {ok});
const Qualified=z.sql.Enum(.{.schema="dep",.name="mood"},enum {ok});
const R=z.sql.Composite(.{.extension="demo",.name="row"},struct {n:i32});
const WrongRow=z.sql.Composite(R.identity,struct {n:i64});
const Named=struct {pub fn next(_: *@This()) z.sql.StreamStep(E) {@compileError("metadata analyzed next");}};
const BadNamed=struct {pub fn next(_: *@This()) z.sql.StreamStep(Wrong) {@compileError("metadata analyzed next");}};
const Table=struct {pub fn next(_: *@This()) z.sql.StreamStep(struct {mood:z.sql.Array(Wrong)}) {@compileError("metadata analyzed next");}};
const Composite=struct {pub fn next(_: *@This()) z.sql.StreamStep(WrongRow) {@compileError("metadata analyzed next");}};
fn named() Named {@compileError("metadata analyzed factory");}
fn badNamed() BadNamed {@compileError("metadata analyzed factory");}
fn table() Table {@compileError("metadata analyzed factory");}
fn composite() Composite {@compileError("metadata analyzed factory");}
fn foreign(_:Foreign) Named {@compileError("metadata analyzed factory");}
fn qualified(_:Qualified) Named {@compileError("metadata analyzed factory");}
fn badInput(_:Wrong) Good {@compileError("metadata analyzed factory");}
'
for entry in \
	'.{d.streamFunction("f","a",factory,.{}),d.function("f","b",probe,.{})}|duplicate SQL overload' \
	'.{d.streamFunction("f","a",factory,.{}),d.streamFunction("f","b",factory,.{})}|duplicate SQL overload' \
	'.{d.streamFunction("f","a",factory,.{}),d.streamFunction("g","a",factory,.{})}|duplicate callback symbol' \
	'.{d.streamFunction("f","a",nullable,.{.strict=true})}|STRICT cannot accept optional arguments' \
	'.{d.streamFunction("f","a",named,.{})}|missing local type declaration' \
	'.{d.define(E),d.streamFunction("f","a",badNamed,.{})}|enum label mismatch' \
	'.{d.define(E),d.streamFunction("f","a",table,.{})}|enum label mismatch' \
	'.{d.define(R),d.streamFunction("f","a",composite,.{})}|composite layout mismatch' \
	'.{d.define(E),d.streamFunction("f","a",composite,.{})}|missing local type declaration' \
	'.{d.define(E),d.streamFunction("f","a",badInput,.{})}|enum label mismatch' \
	'.{d.define(E),d.streamFunction("f","a",foreign,.{})}|foreign extension requires explicit dependency' \
	'.{d.define(E),d.requires("other","dep"),d.streamFunction("f","a",foreign,.{}),d.streamFunction("f","b",qualified,.{})}|duplicate SQL overload'; do
	reject "$stream_ddl_prefix comptime {_ = d.render(\"demo\",${entry%|*});}" "${entry#*|}" "$@"
done
# A declared prerequisite and its explicit-schema alias normalize identically;
# differing input lists still form valid overloads. Bodies stay poisoned.
probe "$stream_ddl_prefix comptime {_ = d.render(\"demo\",.{d.define(E),d.requires(\"other\",\"dep\"),d.streamFunction(\"f\",\"a\",foreign,.{}),d.streamFunction(\"g\",\"b\",qualified,.{}),d.streamFunction(\"f\",\"c\",factory,.{})});}"
zig build -p "$work/stage" "$@"
# SQL-4B uses the same reflected roles for native, bare DDL and rendered DDL.
parallel_prefix='
const d=z.sql.ddl;
fn probe(x:i32) i32 {return x;}
fn step(s:?i64,x:?i32) ?i64 {return if(x) |n| (s orelse 0)+n else s;}
fn merge(a:?i64,b:?i64) ?i64 {return if(b) |n| (a orelse 0)+n else a;}
fn final(s:?i64) ?i64 {return s;}
const parts=.{.step=.{.symbol="s",.func=step},.combine=.{.symbol="c",.func=merge},.final=.{.symbol="f",.func=final}};
const T=struct {n:i64};
const State=z.sql.AggregateState(T);
fn ms(s:*State,x:?i32) void {if(x) |n| {const previous=if(s.value) |v| v.n else 0; s.value=.{.n=previous+n};}}
fn mc(s:*State,r:?*const T) void {if(r) |v| {const previous=if(s.value) |p| p.n else 0; s.value=.{.n=previous+v.n};}}
fn mf(s:?*const T) ?i64 {return if(s) |v| v.n else null;}
fn serial(_: *const T) []const u8 {return "fixture";}
fn deserial(_: []const u8) T {return .{.n=1};}
const managed=.{.step=.{.symbol="ms",.func=ms},.combine=.{.symbol="mc",.func=mc},.final=.{.symbol="mf",.func=mf},.serial=.{.symbol="ss",.func=serial},.deserial=.{.symbol="ds",.func=deserial}};
'
# These are standalone external consumers, not metadata-only successes.
probe "$parallel_prefix"'
fn required(s:i64,x:i64) i64 {return s+x;}
fn nullable(s:?i64,x:i32) i64 {return (s orelse 0)+x;}
fn optionalMerge(a:?i64,b:?i64) i64 {return (a orelse 0)+(b orelse 0);}
fn strictMerge(a:i64,b:i64) i64 {return a+b;}
fn strictFinal(s:i64) i64 {return s;}
comptime {
  z.sql.parallelAggregate(parts);
  d.register(.{d.parallelAggregate("managed",managed,.{.parallel=.safe})});
  d.register(.{d.parallelAggregate("required",.{.step=.{.symbol="rs",.func=required},.combine=.{.symbol="rc",.func=optionalMerge},.final=.{.symbol="rf",.func=final}},.{.step=.{.strict=true}})});
  d.register(.{d.parallelAggregate("nullable",.{.step=.{.symbol="ns",.func=nullable},.combine=.{.symbol="nc",.func=optionalMerge},.final=.{.symbol="nf",.func=final}},.{})});
  const strict_parts=.{.step=.{.symbol="is",.func=required},.combine=.{.symbol="ic",.func=strictMerge},.final=.{.symbol="ifn",.func=strictFinal}};
  d.register(.{d.parallelAggregate("initialized",strict_parts,.{.initial="0",.parallel=.restricted,.step=.{.strict=true},.combine=.{.strict=true},.final=.{.strict=true}})});
  _ = d.render("demo",.{d.parallelAggregate("first_item",strict_parts,.{.step=.{.strict=true},.combine=.{.strict=true},.final=.{.strict=true}})});
}'
zig build -p "$work/stage" "$@"
# Direct exports must guard the same callback namespace even without DDL.
symbol_prefix="$parallel_prefix"'
fn audit(_: *const z.sql.EventTrigger) void {}
fn row(_: *z.sql.Trigger) z.sql.TriggerAction {return .proceed;}
fn rows(_: *z.sql.SetOf(i32)) void {}
const Stream=struct {pub fn next(_: *@This()) z.sql.StreamStep(i32) {return .done;}};
fn factory() Stream {return .{};}
const Token=z.sql.Custom(.{.schema="a",.name="token"},struct {
  pub const Value=i32;
  pub const storage:z.sql.StorageLayout=.{.length=4,.alignment=.int};
  pub fn parse(_:[]const u8) !i32 {return 1;}
  pub fn format(_:i32) ![:0]const u8 {return "1";}
  pub fn encode(_:i32) ![]const u8 {return "1234";}
  pub fn decode(_:[]const u8) !i32 {return 1;}
});
'
for entry in \
	'parallelAggregate(.{.step=.{.symbol="_PG_init",.func=step},.combine=parts.combine,.final=parts.final})|reserved callback symbol' \
	'streamFunction("_PG_init",factory)|reserved callback symbol' \
	'eventTrigger("_PG_init",audit)|reserved callback symbol' \
	'function("Pg_magic_func",probe)|reserved callback symbol' \
	'setFunction("pg_finfo_bad",rows)|reserved callback symbol' \
	'baseType(Token,"input","_PG_fini")|reserved callback symbol' \
	'function("",probe)|callback symbol must be a C identifier' \
	'trigger("1bad",row)|callback symbol must be a C identifier' \
	'aggregate("s",step,"bad-symbol",final)|callback symbol must be a C identifier' \
	'parallelAggregate(.{.step=managed.step,.combine=managed.combine,.final=managed.final,.serial=.{.symbol="ss\x00tail",.func=serial},.deserial=managed.deserial})|callback symbol must be a C identifier'; do
	reject "$symbol_prefix comptime {z.sql.${entry%|*};}" "${entry#*|}" "$@"
done
for registration in 'z.sql.parallelAggregate(bad);' '_ = d.parallelAggregate("agg",bad,.{});' '_ = d.render("demo",.{d.parallelAggregate("agg",bad,.{})});'; do
	for entry in \
		'const bad=.{.step=.{.symbol="s"},.combine=parts.combine,.final=parts.final};|step role requires .symbol and .func' \
		'const bad=.{.step=parts.step,.combine=parts.combine,.final=parts.final,.extra=1};|unsupported parallel aggregate role' \
		'fn wrong(_:u32,_:i32) u32 {return 1;} const bad=.{.step=.{.symbol="s",.func=wrong},.combine=parts.combine,.final=parts.final};|argument 1 has no SQL type' \
		'fn wrong(_:?i64) u32 {return 1;} const bad=.{.step=parts.step,.combine=parts.combine,.final=.{.symbol="f",.func=wrong}};|result has no SQL type' \
		'fn wrong(_:?i32,_:?i32) ?i32 {return null;} const bad=.{.step=parts.step,.combine=.{.symbol="c",.func=wrong},.final=parts.final};|combine arguments and result must match the state type' \
		'const bad=.{.step=managed.step,.combine=managed.combine,.final=managed.final};|managed internal aggregate requires serial and deserial roles' \
		'const bad=.{.step=managed.step,.combine=managed.combine,.final=managed.final,.serial=managed.serial};|managed internal aggregate requires serial and deserial roles' \
		'const bad=.{.step=parts.step,.combine=parts.combine,.final=parts.final,.serial=managed.serial};|serial/deserial require managed internal aggregate state' \
		'fn wrong(_: *T) []const u8 {return "fixture";} const bad=.{.step=managed.step,.combine=managed.combine,.final=managed.final,.serial=.{.symbol="ss",.func=wrong},.deserial=managed.deserial};|managed serial requires (*const T) -> []const u8 or ![]const u8' \
		'const Other=struct {n:i64}; fn wrong(_: []const u8) Other {return .{.n=1};} const bad=.{.step=managed.step,.combine=managed.combine,.final=managed.final,.serial=managed.serial,.deserial=.{.symbol="ds",.func=wrong}};|managed deserial requires ([]const u8) -> T or !T' \
		'fn wrong(_: *State,_: ?*T) void {} const bad=.{.step=managed.step,.combine=.{.symbol="mc",.func=wrong},.final=managed.final,.serial=managed.serial,.deserial=managed.deserial};|managed combine requires (*AggregateState(T), ?*const T) -> void or !void' \
		'fn nullable(s:?i64,x:i32) i64 {return (s orelse 0)+x;} fn required(s:i64) i64 {return s;} const bad=.{.step=.{.symbol="s",.func=nullable},.combine=parts.combine,.final=.{.symbol="f",.func=required}};|nullable parallel combine result requires optional combine state and final input' \
		'fn wrong(_: *State,_:u32) void {} const bad=.{.step=.{.symbol="ms",.func=wrong},.combine=managed.combine,.final=managed.final,.serial=managed.serial,.deserial=managed.deserial};|managed step argument has no SQL type' \
		'fn wrong(_: ?*const T) u32 {return 1;} const bad=.{.step=managed.step,.combine=managed.combine,.final=.{.symbol="mf",.func=wrong},.serial=managed.serial,.deserial=managed.deserial};|managed final result has no SQL type'; do
		reject "$parallel_prefix ${entry%|*} comptime {$registration}" "${entry#*|}" "$@"
	done
done
# Option validation must also run for unrendered bare metadata.
for registration in '_ = d.parallelAggregate("agg",CALLBACKS,OPTIONS);' '_ = d.render("demo",.{d.parallelAggregate("agg",CALLBACKS,OPTIONS)});'; do
	for entry in \
		'parts|.{.step=.{.strict=true}}|STRICT cannot accept optional arguments' \
		'.{.step=.{.symbol="bad-symbol",.func=step},.combine=parts.combine,.final=parts.final}|.{}|callback symbol must be a C identifier' \
		'.{.step=.{.symbol="pg_finfo_bad",.func=step},.combine=parts.combine,.final=parts.final}|.{}|reserved callback symbol' \
		'parts|.{.serial=.{.strict=true}}|serial/deserial options require managed internal state' \
		'managed|.{.initial="0"}|internal aggregate cannot have initial' \
		'managed|.{.step=.{.strict=true}}|managed step/combine/final must not be STRICT' \
		'managed|.{.combine=.{.strict=true}}|managed step/combine/final must not be STRICT' \
		'managed|.{.final=.{.strict=true}}|managed step/combine/final must not be STRICT' \
		'managed|.{.serial=.{.strict=false}}|managed serial/deserial must be STRICT' \
		'managed|.{.deserial=.{.strict=false}}|managed serial/deserial must be STRICT'; do
		callbacks=${entry%%|*} rest=${entry#*|}
		options=${rest%%|*} diagnostic=${rest#*|}
		source=${registration//CALLBACKS/$callbacks}
		source=${source//OPTIONS/$options}
		reject "$parallel_prefix comptime {$source}" "$diagnostic" "$@"
	done
done
parallel_ddl_prefix="$parallel_prefix"'
fn required(s:i64,x:i32) i64 {return s+x;}
fn requiredMerge(a:i64,b:i64) i64 {return a+b;}
fn requiredFinal(s:i64) i64 {return s;}
fn nonnull(s:?i64,x:i32) i64 {return (s orelse 0)+x;}
fn nonnullMerge(a:?i64,b:?i64) i64 {return (a orelse 0)+(b orelse 0);}
const E=z.sql.Enum(.{.extension="demo",.name="mood"},enum {ok});
const Wrong=z.sql.Enum(E.identity,enum {sad});
fn named(s:?E,_:i32) ?E {return s;}
fn namedMerge(a:?E,b:?E) ?E {return a orelse b;}
fn namedFinal(s:?E) ?E {return s;}
fn badNamed(s:?Wrong,_:i32) ?Wrong {return s;}
fn badMerge(a:?Wrong,b:?Wrong) ?Wrong {return a orelse b;}
fn badFinal(s:?Wrong) ?Wrong {return s;}
const named_parts=.{.step=.{.symbol="ns",.func=named},.combine=.{.symbol="nc",.func=namedMerge},.final=.{.symbol="nf",.func=namedFinal}};
const bad_parts=.{.step=.{.symbol="bs",.func=badNamed},.combine=.{.symbol="bc",.func=badMerge},.final=.{.symbol="bf",.func=badFinal}};
'
for entry in \
	'.{d.parallelAggregate("agg",.{.step=.{.symbol="s",.func=required},.combine=.{.symbol="c",.func=nonnullMerge},.final=parts.final},.{})}|step requires optional state or STRICT without initial' \
	'.{d.parallelAggregate("agg",.{.step=.{.symbol="s",.func=nonnull},.combine=.{.symbol="c",.func=requiredMerge},.final=parts.final},.{})}|combine requires optional states or STRICT without initial' \
	'.{d.parallelAggregate("agg",.{.step=.{.symbol="s",.func=nonnull},.combine=.{.symbol="c",.func=nonnullMerge},.final=.{.symbol="f",.func=requiredFinal}},.{})}|final requires optional state or STRICT without initial' \
	'.{d.parallelAggregate("agg",parts,.{}),d.function("other","s",probe,.{})}|duplicate callback symbol' \
	'.{d.parallelAggregate("agg",parts,.{}),d.parallelAggregate("agg",.{.step=.{.symbol="s2",.func=step},.combine=.{.symbol="c2",.func=merge},.final=.{.symbol="f2",.func=final}},.{})}|duplicate SQL overload' \
	'.{d.parallelAggregate("agg",parts,.{}),d.aggregate("agg","os",step,"of",final,.{})}|duplicate SQL overload' \
	'.{d.parallelAggregate("agg",parts,.{}),d.function("agg","other",probe,.{})}|duplicate SQL overload' \
	'.{d.parallelAggregate("agg",named_parts,.{})}|missing local type declaration' \
	'.{d.define(E),d.parallelAggregate("agg",bad_parts,.{})}|enum label mismatch'; do
	reject "$parallel_ddl_prefix comptime {_ = d.render(\"demo\",${entry%|*});}" "${entry#*|}" "$@"
done
# Missing local SQL dependencies must also be found on managed inputs/results;
# private T/deserial results are intentionally NOT SQL dependencies.
for role in input output; do
	if [[ $role == input ]]; then
		fn='fn namedStep(_: *State,_:E) void {}'
		parts='.{.step=.{.symbol="ms",.func=namedStep},.combine=managed.combine,.final=managed.final,.serial=managed.serial,.deserial=managed.deserial}'
	else
		fn='fn namedFinal(_: ?*const T) ?E {return null;}'
		parts='.{.step=managed.step,.combine=managed.combine,.final=.{.symbol="mf",.func=namedFinal},.serial=managed.serial,.deserial=managed.deserial}'
	fi
	reject "$parallel_prefix const E=z.sql.Enum(.{.extension=\"demo\",.name=\"missing\"},enum {ok}); $fn comptime {_ = d.render(\"demo\",.{d.parallelAggregate(\"agg\",$parts,.{})});}" 'missing local type declaration' "$@"
done
# SQL-4C is opt-in and does not add Inverse to the scalar codec.
moving_prefix='
fn probe(x:i32) i32 {return x;}
fn step(s:i32,x:i32) i32 {return s+x;}
fn final(s:?i32) ?i32 {return s;}
fn enter(s:?i32,x:i32) i32 {return (s orelse 0)+x;}
fn leave(s:i32,x:i32) z.sql.Inverse(i32) {return .{.applied=s-x};}
fn optionalEnter(s:?i32,x:?i32) i32 {return (s orelse 0)+(x orelse 0);}
fn optionalLeave(s:i32,x:?i32) z.sql.Inverse(i32) {return .{.applied=s-(x orelse 0)};}
const plain=.{.step=.{.symbol="s",.func=step},.final=.{.symbol="f",.func=final}};
const moving=.{.step=.{.symbol="ms",.func=enter},.inverse=.{.symbol="mi",.func=leave}};
'
for entry in \
	'const bad=.{};|requires only .plain and .moving branches' \
	'const bad=.{.plain=plain,.moving=moving,.extra=1};|requires only .plain and .moving branches' \
	'const bad=.{.plain=.{.step=plain.step},.moving=moving};|plain branch requires step and final' \
	'const bad=.{.plain=.{.step=plain.step,.final=plain.final,.extra=1},.moving=moving};|unsupported moving plain role' \
	'const bad=.{.plain=plain,.moving=.{.step=moving.step}};|moving branch requires step, inverse and optional final only' \
	'const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.extra=1}};|moving branch requires step, inverse and optional final only' \
	'const bad=.{.plain=plain,.moving=.{.step=1,.inverse=moving.inverse}};|role must provide .symbol and .func' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms"},.inverse=moving.inverse}};|role requires .symbol and .func' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=enter,.extra=1},.inverse=moving.inverse}};|role accepts only .symbol and .func' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="",.func=enter},.inverse=moving.inverse}};|callback symbol must not be empty' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="bad-symbol",.func=enter},.inverse=moving.inverse}};|callback symbol must be a C identifier' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="pg_finfo_bad",.func=enter},.inverse=moving.inverse}};|reserved callback symbol' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="s",.func=enter},.inverse=moving.inverse}};|callback symbols must be unique' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=1},.inverse=moving.inverse}};|expected a function callback' \
	'const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=1}}};|expected a function callback' \
	'fn wrong() i32 {return 1;} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wrong},.inverse=moving.inverse}};|moving step requires a state argument' \
	'fn wrong(_:i32,_:i32) ?i32 {return null;} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wrong},.inverse=moving.inverse}};|moving step must return a non-optional concrete SQL state' \
	'fn wrong(_:i32,_:i32) void {} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wrong},.inverse=moving.inverse}};|moving step must return a non-optional concrete SQL state' \
	'fn wrong(_:i64,_:i32) i32 {return 0;} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wrong},.inverse=moving.inverse}};|moving step state and result must match' \
	'fn wrong(_:i32,_:i32) z.sql.Inverse(i64) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving inverse must return exact Inverse(M)' \
	'fn wrong(_:i32,_:i32) z.sql.Inverse(?i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving inverse must return exact Inverse(M)' \
	'fn wrong(_:i32,_:i32) union(enum) {applied:i32,restart} {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving inverse must return exact Inverse(M)' \
	'fn wrong() z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving inverse requires a non-optional matching state argument' \
	'fn wrong(_:?i32,_:i32) z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving inverse requires a non-optional matching state argument' \
	'fn wrong(_:i64,_:i32) z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving inverse requires a non-optional matching state argument' \
	'fn wrong(_:i32) z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving step and inverse arguments must match' \
	'fn wrong(_:i32,_:i64) z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|moving step and inverse arguments must match' \
	'const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=optionalEnter},.inverse=moving.inverse}};|moving inverse must accept nullable step inputs' \
	'fn wrong(s:i32,_:i64) i32 {return s;} fn inv(s:i32,_:i64) z.sql.Inverse(i32) {return .{.applied=s};} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wrong},.inverse=.{.symbol="mi",.func=inv}}};|plain and moving SQL inputs must match' \
	'fn wrong(s:i32,_:i32,_:i32) i32 {return s;} fn inv(s:i32,_:i32,_:i32) z.sql.Inverse(i32) {return .{.applied=s};} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wrong},.inverse=.{.symbol="mi",.func=inv}}};|plain and moving SQL inputs must match' \
	'fn wrong(_:?i32) ?i64 {return null;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.final=.{.symbol="mf",.func=wrong}}};|plain and moving SQL results must match' \
	'fn wrong(_:?i64) ?i32 {return null;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.final=.{.symbol="mf",.func=wrong}}};|aggregate transition and final state types must match' \
	'fn wrong() i32 {return 0;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.final=.{.symbol="mf",.func=wrong}}};|aggregate final requires exactly one state argument' \
	'fn wide(s:i64,_:i32) i64 {return s;} fn inv(s:i64,_:i32) z.sql.Inverse(i64) {return .{.applied=s};} const bad=.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=wide},.inverse=.{.symbol="mi",.func=inv}}};|moving without final requires state matching the plain SQL result' \
	'fn wrong(_:i32,_:z.pg.FunctionCallInfo,_:z.pg.FunctionCallInfo,_:i32) z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|repeated FunctionCallInfo' \
	'fn wrong(_:i32,_:u32) z.sql.Inverse(i32) {return .restart;} const bad=.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrong}}};|argument 2 has no SQL type'; do
	reject "$moving_prefix ${entry%|*} comptime {z.sql.movingAggregate(bad);}" "${entry#*|}" "$@"
done
reject 'fn probe(_:z.sql.Inverse(i32)) i32 {return 1;}' 'argument 1 has no SQL type' "$@"
reject 'fn probe() z.sql.Inverse(i32) {return .restart;}' 'result has no SQL type' "$@"
reject 'fn probe() z.sql.Inverse(void) {return .restart;}' 'result has no SQL type' "$@"
# Named InvalidOid descriptors still compare exact qualified SQL identities.
reject "$moving_prefix"'
const A=z.sql.Enum(.{.schema="a",.name="mood"},enum {ok});
const B=z.sql.Enum(.{.schema="b",.name="mood"},enum {ok});
fn ps(s:A,_:i32) A {return s;}
fn pf(s:?A) ?A {return s;}
fn ms(s:B,_:i32) B {return s;}
fn mi(s:B,_:i32) z.sql.Inverse(B) {return .{.applied=s};}
comptime {z.sql.movingAggregate(.{.plain=.{.step=.{.symbol="s",.func=ps},.final=.{.symbol="f",.func=pf}},.moving=.{.step=.{.symbol="ms",.func=ms},.inverse=.{.symbol="mi",.func=mi}}});}
' 'moving without final requires state matching the plain SQL result' "$@"
# The maximum valid eight-role registration keeps transport on the plain branch.
probe "$parallel_prefix"'
fn leave(s:*State,x:?i32) z.sql.Inverse(void) {if(x) |n| s.value.?.n-=n; return .applied;}
comptime {z.sql.movingAggregate(.{.plain=managed,.moving=.{
    .step=.{.symbol="wms",.func=ms},.inverse=.{.symbol="wmi",.func=leave},.final=.{.symbol="wmf",.func=mf},
}});}
'
zig build -p "$work/stage" "$@"
# Managed moving roles need a final and the exact private Zig state type.
managed_moving_prefix="$moving_prefix"'
const T=struct {n:i64=0}; const State=z.sql.AggregateState(T);
const Other=struct {n:i64=0};
fn ms(_: *State,_:?i32) void {}
fn mi(_: *State,_:?i32) z.sql.Inverse(void) {return .applied;}
fn mf(_:?*const T) ?i32 {return null;}
const mp=.{.step=.{.symbol="ms",.func=ms},.inverse=.{.symbol="mi",.func=mi},.final=.{.symbol="mf",.func=mf}};
'
for entry in \
	'const bad=.{.plain=plain,.moving=.{.step=mp.step,.inverse=mp.inverse}};|managed moving state requires final' \
	'fn wrong(_:?*const Other) ?i32 {return null;} const bad=.{.plain=plain,.moving=.{.step=mp.step,.inverse=mp.inverse,.final=.{.symbol="mf",.func=wrong}}};|managed final requires (?*const T)' \
	'fn wrong(_: *z.sql.AggregateState(Other),_:?i32) z.sql.Inverse(void) {return .applied;} const bad=.{.plain=plain,.moving=.{.step=mp.step,.inverse=.{.symbol="mi",.func=wrong},.final=mp.final}};|managed inverse requires matching *AggregateState(T)' \
	'fn wrong(_: *State,_:?i32) z.sql.Inverse(i32) {return .{.applied=0};} const bad=.{.plain=plain,.moving=.{.step=mp.step,.inverse=.{.symbol="mi",.func=wrong},.final=mp.final}};|managed inverse must return exact Inverse(void)' \
	'fn wrong(_: *State,_:?i32) void {} const bad=.{.plain=plain,.moving=.{.step=mp.step,.inverse=.{.symbol="mi",.func=wrong},.final=mp.final}};|managed inverse must return exact Inverse(void)' \
	'fn wrong(_: *State,_:i32) z.sql.Inverse(void) {return .applied;} const bad=.{.plain=plain,.moving=.{.step=mp.step,.inverse=.{.symbol="mi",.func=wrong},.final=mp.final}};|moving inverse must accept nullable step inputs' \
	'const bad=.{.plain=.{.step=mp.step,.final=mp.final,.serial=plain.step,.deserial=plain.final},.moving=moving};|unsupported moving plain role' \
	'const bad=.{.plain=.{.step=mp.step,.final=mp.final,.combine=plain.step,.serial=plain.step,.deserial=plain.final,.extra=.{.symbol="extra",.func=step},.extra2=.{.symbol="extra2",.func=step}},.moving=mp};|unsupported parallel aggregate role'; do
	reject "$managed_moving_prefix ${entry%|*} comptime {z.sql.movingAggregate(bad);}" "${entry#*|}" "$@"
done
# A non-STRICT inverse may accept more nulls than its step. State is separate.
probe "$managed_moving_prefix"'
fn requiredEnter(_: *State,_:i32) void {}
comptime {
    for (.{
        .{.step=moving.step,.inverse=.{.symbol="mi",.func=optionalLeave}},
        .{.step=.{.symbol="ms",.func=requiredEnter},.inverse=mp.inverse,.final=mp.final},
    }) |branch| {
        _ = z.sql.ddl.movingAggregate("agg",.{.plain=plain,.moving=branch},.{.plain=.{.step=.{.strict=true}}});
    }
}
'
zig build -p "$work/stage" "$@"
# SQL-4C DDL policies validate eagerly, including unrendered declarations.
moving_ddl_prefix="$moving_prefix"'
const d=z.sql.ddl;
const callbacks=.{.plain=plain,.moving=moving};
const required_moving=.{.step=.{.symbol="ms",.func=step},.inverse=moving.inverse};
fn requiredFinal(s:i32) i32 {return s;}
fn requiredCombine(a:i32,b:i32) i32 {return a+b;}
fn wrongResult(s:?i32) ?i64 {return s;}
fn wideEnter(s:i64,x:i32) i64 {return s+x;}
fn wideLeave(s:i64,x:i32) z.sql.Inverse(i64) {return .{.applied=s-x};}
fn wrongInverse(_:i32,_:i32) z.sql.Inverse(i64) {return .restart;}
'
for registration in '_ = d.movingAggregate("agg",CALLBACKS,OPTIONS);' '_ = d.render("demo",.{d.movingAggregate("agg",CALLBACKS,OPTIONS)});'; do
	for entry in \
		'callbacks|.{}|step requires optional state or STRICT without initial' \
		'.{.plain=.{.step=plain.step,.combine=.{.symbol="c",.func=requiredCombine},.final=plain.final},.moving=moving}|.{.plain=.{.step=.{.strict=true}}}|combine requires optional states or STRICT without initial' \
		'.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.final=.{.symbol="mf",.func=wrongResult}}}|.{.plain=.{.step=.{.strict=true}}}|plain and moving SQL results must match' \
		'.{.plain=.{.step=plain.step,.final=.{.symbol="f",.func=wrongResult}},.moving=.{.step=.{.symbol="ms",.func=wideEnter},.inverse=.{.symbol="mi",.func=wideLeave}}}|.{.plain=.{.step=.{.strict=true}},.moving=.{.step=.{.strict=true},.inverse=.{.strict=true}}}|STRICT aggregate without initial requires a first input matching its state type' \
		'.{.plain=plain,.moving=.{.step=moving.step,.inverse=.{.symbol="mi",.func=wrongInverse}}}|.{}|moving inverse must return exact Inverse(M)' \
		'callbacks|.{.plain=.{.step=.{.strict=true}},.moving=.{.inverse=.{.strict=true}}}|matching STRICT policies' \
		'.{.plain=plain,.moving=required_moving}|.{.plain=.{.step=.{.strict=true}}}|step requires optional state or STRICT without initial' \
		'callbacks|.{.plain=.{.step=.{.strict=true}},.moving=.{.final=.{}}}|moving final options require a final role' \
		'callbacks|.{.plain=.{.step=.{.strict=true},.combine=.{}}}|combine options require a combine role' \
		'callbacks|.{.plain=.{.step=.{.strict=true},.serial=.{}}}|serial/deserial options require managed parallel state' \
		'callbacks|.{.plain=.{.step=.{.strict=true},.deserial=.{}}}|serial/deserial options require managed parallel state' \
		'.{.plain=plain,.moving=.{.step=.{.symbol="ms",.func=optionalEnter},.inverse=.{.symbol="mi",.func=optionalLeave}}}|.{.plain=.{.step=.{.strict=true}},.moving=.{.step=.{.strict=true},.inverse=.{.strict=true}}}|STRICT cannot accept optional arguments' \
		'.{.plain=plain,.moving=.{.step=required_moving.step,.inverse=.{.symbol="mi",.func=optionalLeave}}}|.{.plain=.{.step=.{.strict=true}},.moving=.{.step=.{.strict=true},.inverse=.{.strict=true}}}|STRICT cannot accept optional arguments' \
		'.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.final=.{.symbol="mf",.func=requiredFinal}}}|.{.plain=.{.step=.{.strict=true}}}|final requires optional state or STRICT without initial' \
		'.{.plain=.{.step=plain.step,.final=.{.symbol="f",.func=requiredFinal}},.moving=moving}|.{.plain=.{.step=.{.strict=true}}}|final requires optional state or STRICT without initial' \
		'.{.plain=plain,.moving=.{.step=moving.step,.inverse=moving.inverse,.final=.{.symbol="agg",.func=final}}}|.{.plain=.{.step=.{.strict=true}}}|duplicate SQL overload' \
		'.{.plain=plain,.moving=.{.step=.{.symbol="mi",.func=enter},.inverse=moving.inverse}}|.{.plain=.{.step=.{.strict=true}}}|callback symbols must be unique'; do
		callbacks=${entry%%|*} rest=${entry#*|}
		options=${rest%%|*} diagnostic=${rest#*|}
		source=${registration//CALLBACKS/$callbacks}
		source=${source//OPTIONS/$options}
		reject "$moving_ddl_prefix comptime {$source}" "$diagnostic" "$@"
	done
	source=${registration//CALLBACKS/bad}
	options='.{.plain=.{.step=.{.strict=true}}}'
	source=${source//OPTIONS/$options}
	reject "$moving_ddl_prefix"'
fn wide(s:i64,x:i32) i64 {return s+x;}
fn wideFinal(s:?i64) ?i32 {return if(s) |n| @intCast(n) else null;}
const bad=.{.plain=.{.step=.{.symbol="s",.func=wide},.final=.{.symbol="f",.func=wideFinal}},.moving=moving};
comptime {'"$source"'}
' 'STRICT aggregate without initial requires a first input matching its state type' "$@"
done
# All eight roles compile through DDL registration. Private T is not a dependency.
probe "$parallel_prefix"'
fn leave(s:*State,x:?i32) z.sql.Inverse(void) {if(x) |n| s.value.?.n-=n; return .applied;}
comptime {d.register(.{d.movingAggregate("all_roles",.{.plain=managed,.moving=.{
    .step=.{.symbol="wms",.func=ms},.inverse=.{.symbol="wmi",.func=leave},.final=.{.symbol="wmf",.func=mf},
}},.{.parallel=.safe})});}
'
zig build -p "$work/stage" "$@"
managed_ddl_prefix="$parallel_prefix"'
fn leave(_: *State,_:?i32) z.sql.Inverse(void) {@compileError("metadata analyzed inverse");}
const window=.{.step=.{.symbol="wms",.func=ms},.inverse=.{.symbol="wmi",.func=leave},.final=.{.symbol="wmf",.func=mf}};
const callbacks=.{.plain=managed,.moving=window};
'
for registration in '_ = d.movingAggregate("agg",callbacks,OPTIONS);' '_ = d.render("demo",.{d.movingAggregate("agg",callbacks,OPTIONS)});'; do
	for entry in \
		'.{.plain=.{.initial="0"}}|internal branch cannot have initial' \
		'.{.moving=.{.initial="0"}}|internal branch cannot have initial' \
		'.{.plain=.{.step=.{.strict=true}}}|managed step/final must not be STRICT' \
		'.{.plain=.{.final=.{.strict=true}}}|managed step/final must not be STRICT' \
		'.{.plain=.{.combine=.{.strict=true}}}|managed combine must not be STRICT' \
		'.{.plain=.{.serial=.{.strict=false}}}|managed serial/deserial must be STRICT' \
		'.{.plain=.{.deserial=.{.strict=false}}}|managed serial/deserial must be STRICT' \
		'.{.moving=.{.step=.{.strict=true},.inverse=.{.strict=true}}}|managed step/final must not be STRICT' \
		'.{.moving=.{.inverse=.{.strict=true}}}|matching STRICT policies' \
		'.{.moving=.{.final=.{.strict=true}}}|managed step/final must not be STRICT'; do
		source=${registration//OPTIONS/${entry%|*}}
		reject "$managed_ddl_prefix comptime {$source}" "${entry#*|}" "$@"
	done
done
moving_named_prefix="$moving_ddl_prefix"'
const E=z.sql.Enum(.{.extension="demo",.name="mood"},enum {ok});
const Wrong=z.sql.Enum(E.identity,enum {sad});
const Foreign=z.sql.Enum(.{.extension="other",.name="mood"},enum {ok});
const Qualified=z.sql.Enum(.{.schema="dep",.name="mood"},enum {ok});
fn ns(_: ?E,_:E) E {@compileError("metadata analyzed step");}
fn nf(_: ?E) ?E {@compileError("metadata analyzed final");}
fn ni(_: E,_:E) z.sql.Inverse(E) {@compileError("metadata analyzed inverse");}
fn badInverse(_: Wrong,_:E) z.sql.Inverse(E) {@compileError("metadata analyzed inverse");}
const named=.{.plain=.{.step=.{.symbol="ns",.func=ns},.final=.{.symbol="nf",.func=nf}},.moving=.{.step=.{.symbol="nms",.func=ns},.inverse=.{.symbol="nmi",.func=ni}}};
fn foreignStep(_: ?i32,_:Foreign) i32 {@compileError("metadata analyzed step");}
fn qualifiedStep(_: Qualified) i32 {@compileError("metadata analyzed step");}
fn foreignInverse(_: i32,_:Foreign) z.sql.Inverse(i32) {@compileError("metadata analyzed inverse");}
const foreign_parts=.{.plain=.{.step=.{.symbol="fs",.func=foreignStep},.final=plain.final},.moving=.{.step=.{.symbol="fms",.func=foreignStep},.inverse=.{.symbol="fmi",.func=foreignInverse}}};
fn foreignState(_: ?Foreign,_:E) Foreign {@compileError("metadata analyzed step");}
fn foreignStateInverse(_: Foreign,_:E) z.sql.Inverse(Foreign) {@compileError("metadata analyzed inverse");}
const wrong_identity=.{.plain=named.plain,.moving=.{.step=.{.symbol="fs",.func=foreignState},.inverse=.{.symbol="fi",.func=foreignStateInverse}}};
'
for registration in '_ = d.movingAggregate("agg",wrong_identity,.{});' '_ = d.render("demo",.{d.movingAggregate("agg",wrong_identity,.{})});'; do
	reject "$moving_named_prefix comptime {$registration}" 'moving without final requires state matching the plain SQL result' "$@"
done
for entry in \
	'.{d.movingAggregate("agg",named,.{})}|missing local type declaration' \
	'.{d.define(E),d.movingAggregate("agg",.{.plain=named.plain,.moving=.{.step=named.moving.step,.inverse=.{.symbol="nmi",.func=badInverse}}},.{})}|enum label mismatch' \
	'.{d.movingAggregate("agg",foreign_parts,.{})}|foreign extension requires explicit dependency' \
	'.{d.requires("other","dep"),d.movingAggregate("agg",foreign_parts,.{}),d.function("agg","other",qualifiedStep,.{})}|duplicate SQL overload' \
	'.{d.movingAggregate("agg",callbacks,.{.plain=.{.step=.{.strict=true}}}),d.function("other","ms",probe,.{})}|duplicate callback symbol' \
	'.{d.movingAggregate("agg",callbacks,.{.plain=.{.step=.{.strict=true}}}),d.aggregate("agg","os",step,"of",final,.{.step=.{.strict=true}})}|duplicate SQL overload'; do
	reject "$moving_named_prefix comptime {_ = d.render(\"demo\",${entry%|*});}" "${entry#*|}" "$@"
done
probe "$moving_named_prefix"'
comptime {
    _ = d.movingAggregate("bare",named,.{});
    _ = d.render("demo",.{d.define(E),d.movingAggregate("named",named,.{})});
    _ = d.render("demo",.{d.requires("other","dep"),d.movingAggregate("foreign",foreign_parts,.{})});
    _ = d.render("demo",.{d.movingAggregate("initialized",.{.plain=plain,.moving=required_moving},.{.plain=.{.initial="1"},.moving=.{.initial="2"}})});
}
'
zig build -p "$work/stage" "$@"
# SQL-4D keeps native function declarations separate from database activation.
# Login gates follow this probe's actual PG_CONFIG SDK, not the host server.
event_sdk_version=$("${PG_CONFIG:-pg_config}" --version)
if [[ ! $event_sdk_version =~ ^PostgreSQL[[:space:]]([0-9]+) ]]; then
	printf 'Cannot determine event trigger SDK version: %s\n' "$event_sdk_version" >&2
	exit 1
fi
event_sdk_major=${BASH_REMATCH[1]}
event_ddl_before=$rejected
event_ddl_prefix='
const d=z.sql.ddl;
fn probe(x:i32) i32 {return x;}
fn audit(_: *const z.sql.EventTrigger) void {}
fn fallible(_: *const z.sql.EventTrigger) !void {}
fn explicit(_: *const z.sql.EventTrigger) error{Failed}!void {}
fn empty() void {}
fn row(_: *z.sql.Trigger) z.sql.TriggerAction {return .proceed;}
const Audit=d.eventTrigger("audit_ddl","audit_ddl",audit);
const End=d.bindEventTrigger("audit_changes",Audit,.{.event=.ddl_command_end,.tags=&.{"CREATE TABLE","ALTER TABLE"}});
const Drop=d.bindEventTrigger("audit_drop",Audit,.{.event=.sql_drop});
'
# shellcheck disable=SC2016 # Dollar delimiters are literal Zig source, not shell variables.
probe "$event_ddl_prefix"'
const std=@import("std");
const Poison=struct {fn audit(_: *const z.sql.EventTrigger) !void {@compileError("event callback body reached");}};
comptime {
  z.sql.eventTrigger("direct_audit",fallible);
  d.register(.{End,Drop,Audit,d.eventTrigger("fallible","generated_fallible",fallible),d.eventTrigger("explicit","generated_explicit",explicit)});
  const P=d.eventTrigger("poison","poison",Poison.audit);
  const only=d.render("demo",.{P});
  if(std.mem.find(u8,only,"CREATE EVENT TRIGGER")!=null) @compileError("function activated an event trigger");
  if(End.calls.len!=0 or Audit.calls.len!=1) @compileError("wrong native export count");
  const script=d.render("demo",.{d.bindEventTrigger("poison_binding",P,.{.event=.ddl_command_start}),P});
  if(!std.mem.startsWith(u8,script,only)) @compileError("binding precedes its handler");
  const mixed_case=d.render("demo",.{d.bindEventTrigger("mixed_case",P,.{.event=.ddl_command_end,.tags=&.{"cReAtE tAbLe"}}),P});
  if(std.mem.find(u8,mixed_case,"cReAtE tAbLe")==null or std.mem.find(u8,mixed_case,"CREATE TABLE")!=null) @compileError("tag spelling changed");
  // Unknown command spellings stay PostgreSQL policy, not a Zig allowlist.
  const Odd=d.eventTrigger("audit\x27\x22\x5c$body$","odd_event",Poison.audit);
  _=d.render("demo",.{d.bindEventTrigger("binding\x27\x22\x5c$body$",Odd,.{.event=.ddl_command_end,.tags=&.{"TAG \x27\x22\x5c$body$"}}),Odd});
  _=d.render("demo",.{End,Drop,Audit,d.function("audit_changes","binding_namespace",empty,.{}),d.function("audit_ddl","overload",probe,.{})});
}
'
zig build -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"
# Local validation is eager, with no render/registration required. The same
# malformed declarations also fail when consumed by the renderer.
for consumer in '_ = DECL;' '_ = d.render("demo",.{DECL});'; do
	for entry in \
		'd.eventTrigger("bad","bad",1)|event trigger requires a function callback' \
		'd.eventTrigger("bad","bad",&audit)|event trigger requires a function callback' \
		'd.eventTrigger("bad","bad",empty)|event trigger callback requires exactly one *const sql.EventTrigger parameter' \
		'd.eventTrigger("bad","bad",row)|event trigger callback requires exactly one *const sql.EventTrigger parameter' \
		'd.eventTrigger("bad","bad",probe)|event trigger callback requires exactly one *const sql.EventTrigger parameter' \
		'd.eventTrigger("bad","bad",badResult)|event trigger callback must return void or !void' \
		'd.eventTrigger("","bad",audit)|identifier must be nonempty' \
		'd.eventTrigger("bad\x00","bad",audit)|identifier must be nonempty' \
		'd.eventTrigger("bad","bad-symbol",audit)|callback symbol must be a C identifier' \
		'd.eventTrigger("bad","pg_finfo_bad",audit)|reserved callback symbol' \
		'd.bindEventTrigger("",Audit,.{.event=.sql_drop})|identifier must be nonempty' \
		'd.bindEventTrigger("bad\x00",Audit,.{.event=.sql_drop})|identifier must be nonempty' \
		'd.bindEventTrigger("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",Audit,.{.event=.sql_drop})|identifier must be nonempty' \
		'd.bindEventTrigger("MODULE_PATHNAME",Audit,.{.event=.sql_drop})|unsafe extension substitution' \
		'd.bindEventTrigger("bad",Audit,.{})|missing struct field: event' \
		'd.bindEventTrigger("bad",Audit,.{.event=.sql_drop,.tags=&.{}})|event trigger tags must not be empty' \
		'd.bindEventTrigger("bad",Audit,.{.event=.sql_drop,.tags=&.{""}})|event trigger tag must not be empty' \
		'd.bindEventTrigger("bad",Audit,.{.event=.sql_drop,.tags=&.{"DROP TABLE\x00"}})|SQL text must be NUL-free' \
		'd.bindEventTrigger("bad",Audit,.{.event=.sql_drop,.tags=&.{"DROP TABLE","DROP TABLE"}})|duplicate event trigger tag' \
		'd.bindEventTrigger("bad",Audit,.{.event=.login,.tags=&.{"LOGIN"}})|login event cannot have tags' \
		'd.bindEventTrigger("bad",Audit,.{.event=.login,.tags=&.{}})|login event cannot have tags'; do
		declaration=${entry%|*}
		source=${consumer//DECL/"$declaration"}
		reject "$event_ddl_prefix fn badResult(_: *const z.sql.EventTrigger) i32 {return 1;} comptime {$source}" "${entry#*|}" "$@"
	done
	for handler in 'i32' 'struct {}' 'enum {wrong}' 'd.function("plain","plain",empty,.{})' 'd.trigger("row","row",row)' 'd.requires("other","dep")'; do
		declaration="d.bindEventTrigger(\"bad\",$handler,.{.event=.sql_drop})"
		source=${consumer//DECL/"$declaration"}
		reject "$event_ddl_prefix comptime {$source}" 'binding requires a ddl.eventTrigger handler' "$@"
	done
done
# PostgreSQL compares command tags without ASCII case, including local metadata.
mixed_case_binding='d.bindEventTrigger("audit_changes",Audit,.{.event=.ddl_command_end,.tags=&.{"CREATE TABLE","create table"}})'
reject "$event_ddl_prefix comptime {_ = $mixed_case_binding;}" 'duplicate event trigger tag' "$@"
reject "$event_ddl_prefix comptime {_ = d.render(\"demo\",.{Audit,$mixed_case_binding});}" 'duplicate event trigger tag' "$@"
# Composition rules run identically for native registration and pure rendering.
for consumer in 'd.register(ITEMS);' '_ = d.render("demo",ITEMS);'; do
	for entry in \
		'.{End}|event trigger handler must occur exactly once in items' \
		'.{End,d.eventTrigger("other","other",audit)}|event trigger handler must occur exactly once in items' \
		'.{End,Audit,Audit}|event trigger handler must occur exactly once in items' \
		'.{End,Audit,d.bindEventTrigger("audit_changes",Audit,.{.event=.sql_drop})}|duplicate event trigger binding name' \
		'.{Audit,d.eventTrigger("other","audit_ddl",audit)}|duplicate callback symbol' \
		'.{Audit,d.function("other","audit_ddl",empty,.{})}|duplicate callback symbol' \
		'.{Audit,d.eventTrigger("audit_ddl","other",audit)}|duplicate SQL overload' \
		'.{Audit,d.function("audit_ddl","other",empty,.{})}|duplicate SQL overload' \
		'.{Audit,d.trigger("audit_ddl","other",row)}|duplicate SQL overload'; do
		declarations=${entry%|*}
		source=${consumer//ITEMS/"$declarations"}
		reject "$event_ddl_prefix comptime {$source}" "${entry#*|}" "$@"
	done
done
for consumer in '_ = d.bindEventTrigger("login_binding",Audit,.{.event=.login});' '_ = d.render("demo",.{Login,Audit});' 'd.register(.{Login,Audit});'; do
	source="$event_ddl_prefix const Login=d.bindEventTrigger(\"login_binding\",Audit,.{.event=.login}); comptime {$consumer}"
	if ((event_sdk_major < 17)); then
		reject "$source" 'login event requires PostgreSQL 17 or newer' "$@"
	else
		# Compiler-only metadata/exports: never execute this login binding in SQL.
		probe "$source"
		zig build -p "$work/stage" "$@"
	fi
done
printf 'Event DDL compile contract passed (PG%s; %s rejection probes)\n' "$event_sdk_major" "$((rejected - event_ddl_before))"
printf 'SQL API compile contract passed (%s rejection probes)\n' "$rejected"
