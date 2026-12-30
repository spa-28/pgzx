#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
if [[ -n ${PGZX_DDL_WORK:-} ]]; then
	work=$PGZX_DDL_WORK
	[[ $work == /* && ! -e $work && ! -L $work ]]
	mkdir -- "$work"
else
	work=$(mktemp -d "${TMPDIR:-/tmp}/pgzx-ddl.XXXXXXXX")
	trap 'rm -rf -- "$work"' EXIT
fi
unset DESTDIR PGHOSTADDR PGSERVICE PGOPTIONS
version=$("${PG_CONFIG:-pg_config}" --version)
[[ $version =~ ^PostgreSQL[[:space:]]([0-9]+) ]]
sdk_major=${BASH_REMATCH[1]}
if [[ -n ${PGZX_POSTGRES_VERSION:-} ]]; then
	[[ $sdk_major == "$PGZX_POSTGRES_VERSION" ]]
fi
# shellcheck source=/dev/null
source "$root/ci/stage-sdk.sh"
stage_sdk "$work"
: "${module_subdir:?stage_sdk must set the module directory}"
extension_subdir=share/extension
source_pg_config=${PGZX_SOURCE_PG_CONFIG:-$PGZX_STAGE_SDK}
ln -s "$root" "$work/pgzx"
cp -R "$root/ci/ddl" "$work/app"
cd -- "$work/app"
build() { zig build -j4 "$@" "${args[@]}"; }
args=("$@")
reject() {
	local diagnostic=$1
	shift
	if build "$@" >"$work/reject.log" 2>&1; then
		printf 'Unexpected successful build: %s\n' "$*" >&2
		exit 1
	fi
	grep -F "$diagnostic" "$work/reject.log" || {
		cat "$work/reject.log" >&2
		exit 1
	}
}
# Removing the call removes the step; declaring it must not change default installation.
reject 'no such step: sql' sql -Dsql=false -p "$work/absent"
build -p "$work/default"
test -s "$work/default/$module_subdir/demo.so"
test ! -e "$work/default/$extension_subdir/demo--1.0.sql"
# Debug target + poisoned backend root/hooks still permits metadata-only extraction.
build sql -Dpoison=true -p "$work/first"
build sql -Dpoison=true -p "$work/second"
first=$work/first/$extension_subdir/demo--1.0.sql
second=$work/second/$extension_subdir/demo--1.0.sql
cmp "$first" "$second"
build sql -Dpoison=true -p "$work/first"
# The selected prefix may itself be an alias (as with pglocal's default link).
mkdir "$work/alias-real"
ln -s alias-real "$work/alias"
build sql -Dpoison=true -p "$work/alias"
cmp "$first" "$work/alias-real/$extension_subdir/demo--1.0.sql"
mv "$work/alias-real/$extension_subdir" "$work/alias-untouched"
ln -s "$work/alias-untouched" "$work/alias-real/$extension_subdir"
reject 'SymLink' sql -Dpoison=true -p "$work/alias"
cmp "$first" "$work/alias-untouched/demo--1.0.sql"
# A FIFO without a writer must fail promptly, not block in read-open.
rm "$second"
mkfifo "$second"
status=0
timeout 10s zig build -j4 sql -Dpoison=true -p "$work/second" "${args[@]}" >"$work/fifo.log" 2>&1 || status=$?
[[ $status != 0 && $status != 124 && $status != 137 ]]
grep -F 'ConflictingSqlDestination' "$work/fifo.log"
test -p "$second"
rm "$second"
mkdir "$second"
reject 'ConflictingSqlDestination' sql -Dpoison=true -p "$work/second"
rmdir "$second"
# Revalidate source and destination on cached invocations, never overwrite a conflict.
printf 'sentinel\n' >"$second"
reject 'ConflictingSqlDestination' sql -Dpoison=true -p "$work/second"
[[ $(<"$second") == sentinel ]]
printf 'manual sentinel\n' >extension/demo--1.0.sql
reject 'ConflictingManualSql' sql -Dpoison=true -p "$work/first"
[[ $(<extension/demo--1.0.sql) == 'manual sentinel' ]]
rm extension/demo--1.0.sql
# Both a leaf link and any directory link must be rejected (including dangling links).
rm "$second"
ln -s "$first" "$second"
reject 'SymLink' sql -Dpoison=true -p "$work/second"
rm "$second"
ln -s missing "$second"
reject 'SymLink' sql -Dpoison=true -p "$work/second"
rm "$second"
mv "${second%/*}" "$work/untouched"
ln -s "$work/untouched" "${second%/*}"
reject 'SymLink' sql -Dpoison=true -p "$work/second"
test ! -e "$work/untouched/demo--1.0.sql"
ln -s "$first" extension/demo--1.0.sql
reject 'ConflictingManualSql' sql -Dpoison=true -p "$work/first"
rm extension/demo--1.0.sql
mv extension manual-real
ln -s manual-real extension
reject 'SymLink' sql -Dpoison=true -p "$work/first"
rm extension
mv manual-real extension
reject 'InvalidSqlPath' sql -Dname=../escape -p "$work/first"
test ! -e "$work/first/share/escape--1.0.sql"
# DESTDIR and prefix layout follow the existing installation helpers.
DESTDIR="$work/destdir" build sql -Dpoison=true -p /package
cmp "$first" "$work/destdir/package/$extension_subdir/demo--1.0.sql"
# Synthetic split layout keeps real headers but requires an explicit live module path.
export PGZX_DDL_REAL_PG_CONFIG=$PGZX_STAGE_SDK PGZX_DDL_SPLIT=$work/split
mkdir -p "$work/split/bin" "$work/modules"
cat >"$work/split-pg_config" <<'EOF'
#!/usr/bin/env bash
set -eu
case $1 in
--bindir) printf '%s/bin\n' "$PGZX_DDL_SPLIT" ;;
--sharedir) if [[ ${PGZX_DDL_BAD_SHARE:-0} == 1 ]]; then printf '%s/../escaped\n' "$PGZX_DDL_SPLIT"; else printf '%s/share\n' "$PGZX_DDL_SPLIT"; fi ;;
--pkglibdir) printf '%s/../modules\n' "$PGZX_DDL_SPLIT" ;;
*) exec "$PGZX_DDL_REAL_PG_CONFIG" "$@" ;;
esac
EOF
chmod +x "$work/split-pg_config"
PGZX_DDL_BAD_SHARE=1 PG_CONFIG="$work/split-pg_config" reject 'InvalidSqlPath' sql -p "$work/bad-share" --prefix-lib-dir "$work/modules"
test ! -e "$work/escaped/extension/demo--1.0.sql"
PG_CONFIG="$work/split-pg_config" reject 'PostgreSQL uses a separate module directory.' sql -p "$work/split"
test ! -e "$work/split/share/extension/demo--1.0.sql"
PG_CONFIG="$work/split-pg_config" build sql -p "$work/split" --prefix-lib-dir "$work/modules"
cmp "$first" "$work/split/share/extension/demo--1.0.sql"
# Vary the target CPU and mode without mixing the runner's x86_64 PostgreSQL
# and libc headers with a different ABI. Never execute the target objects.
zig build -j4 sql -Dname=target_metadata -Dpoison=true -Doptimize=Debug -Dtarget=x86_64-linux-gnu -Dcpu=baseline -p "$work/target-debug"
grep -Fq 'CREATE TYPE "node_tag" AS ENUM (' "$work/target-debug/$extension_subdir/target_metadata--1.0.sql"
grep -Fq "'SelectStmt'" "$work/target-debug/$extension_subdir/target_metadata--1.0.sql"
grep -F 'CREATE FUNCTION "mode_echo"(integer) RETURNS integer' "$work/target-debug/$extension_subdir/target_metadata--1.0.sql"
grep -F 'CREATE FUNCTION "arch_echo"(smallint) RETURNS smallint' "$work/target-debug/$extension_subdir/target_metadata--1.0.sql"
zig build -j4 sql -Dname=target_metadata -Dpoison=true -Doptimize=ReleaseFast -Dtarget=x86_64-linux-gnu -Dcpu=x86_64_v3 -p "$work/target-release"
grep -F 'CREATE FUNCTION "mode_echo"(bigint) RETURNS bigint' "$work/target-release/$extension_subdir/target_metadata--1.0.sql"
grep -F 'CREATE FUNCTION "arch_echo"(bigint) RETURNS bigint' "$work/target-release/$extension_subdir/target_metadata--1.0.sql"
# Reject any remaining artifact-context divergence before installing even one byte.
reject 'TargetMetadataMismatch' sql -Dname=artifact_metadata -Dpoison=true -p "$work/target-mismatch"
test ! -e "$work/target-mismatch/$extension_subdir/artifact_metadata--1.0.sql"
# Retain a complete real extension for the separate fresh-cluster creation/move test.
build sql -p "$work/native"
cmp "$first" "$work/native/$extension_subdir/demo--1.0.sql"
build -p "$work/native"
for name in fix5_text fix5_point fix5_base demo_events_extension; do
	build sql -Dname="$name" -p "$work/native"
	cp extension/demo.control "$work/native/$extension_subdir/$name.control"
done
if ((sdk_major >= 17)); then
	build sql -Dname=demo_login -p "$work/native"
	cp extension/demo.control "$work/native/$extension_subdir/demo_login.control"
else
	reject 'login event requires PostgreSQL 17 or newer' sql -Dname=demo_login -p "$work/login-rejected"
	test ! -e "$work/login-rejected/$extension_subdir/demo_login--1.0.sql"
fi
# A successful link with poisoned bodies and no backend undefined imports is the host proof.
count=0
while IFS= read -r -d '' tool; do
	nm -D --undefined-only "$tool" >"$work/host-symbols.log"
	if grep -E 'pgzx_|PG_exception_stack|CurrentMemoryContext|MemoryContextAlloc' "$work/host-symbols.log"; then exit 1; fi
	count=$((count + 1))
done < <(find .zig-cache -type f -name pgzx-ddl -print0)
((count > 0))
printf 'PASS: opt-in, deterministic target SQL, cached conflicts, links, traversal and staged install\n'
if [[ ${PGZX_DDL_BUILD_ONLY:-0} == 1 ]]; then exit 0; fi
# CI has an installed PostgreSQL, not Docker. Relocate it into this disposable test tree.
PRJ_ROOT=$root PG_CONFIG=$source_pg_config "$root/dev/bin/pglocal" "$work/pg" >"$work/pglocal.log" 2>&1
pg=$(realpath "$work/pg/default")
[[ $pg == "$(realpath "$work/pg")/"* ]]
# Ask the relocated binaries, not the staging wrapper. In a split Nix
# installation pg_config is separate and NIX_PGLIBDIR selects the modules.
unset NIX_PGLIBDIR
if [[ -x $pg/bin/pg_config ]]; then
	module_dir=$("$pg/bin/pg_config" --pkglibdir)
	share_dir=$("$pg/bin/pg_config" --sharedir)
else
	module_dir=$pg/$module_subdir
	share_dir=$pg/share/postgresql
	if [[ -f $pg/share/postgres.bki ]]; then share_dir=$pg/share; fi
fi
[[ -f $share_dir/postgres.bki ]] || {
	printf 'Missing relocated catalog: %s\n' "$share_dir" >&2
	exit 1
}
# Never copy through pglocal's aliases into the source installation or Nix store.
for dir in "$module_dir" "$share_dir/extension"; do
	[[ $(realpath -m -- "$dir") == "$pg/"* ]]
done
export NIX_PGLIBDIR="$module_dir"
cp --remove-destination -- "$work/native/$module_subdir/demo.so" "$module_dir/demo.so"
cp --remove-destination -- "$work/native/$extension_subdir/"* "$share_dir/extension/"
export PATH="$pg/bin:$PATH"
# Keep Unix socket paths short even when retained evidence lives deep in the checkout.
PGHOST=$(mktemp -d "${TMPDIR:-/tmp}/pgzx-ddl-socket.XXXXXXXX")
export PGHOST PGPORT=5432 PGUSER=postgres PGDATABASE=postgres
cleanup_server() {
	local status=$?
	if [[ -f $work/data/postmaster.pid ]]; then
		pg_ctl -D "$work/data" -m immediate -w stop || exit 1
	fi
	if ((status)) && [[ -f $work/server.log ]]; then cat "$work/server.log" >&2; fi
	rm -rf -- "$PGHOST"
	if [[ -z ${PGZX_DDL_WORK:-} ]]; then rm -rf -- "$work"; fi
}
trap cleanup_server EXIT
initdb -D "$work/data" -U postgres -A trust --no-sync >"$work/initdb.log"
pg_ctl -D "$work/data" -l "$work/server.log" -o "-c listen_addresses= -k $PGHOST" -w start
PGZX_TEST_DISPOSABLE=1 psql -X -v ON_ERROR_STOP=1 -f "$root/ci/ddl/check.sql"
psql -X -v ON_ERROR_STOP=1 -f "$root/ci/ddl/postscript.sql"
