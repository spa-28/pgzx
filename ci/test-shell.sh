#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/pgzx-shell.XXXXXXXX")
cleanup() {
	# If a regression skips cleanup, remove only directories created by this run.
	if [[ -f $fixture/clusters ]]; then
		while IFS= read -r cluster; do
			case $cluster in
				"$fixture"/pgzx.???????? | "$fixture"/pgzx-extension.????????) rm -rf -- "$cluster" ;;
			esac
		done <"$fixture/clusters"
	fi
	chmod -R u+w "$fixture"
	rm -rf -- "$fixture"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	tail -n 60 -- "$output" >&2
	exit 1
}

# No host PostgreSQL, Zig, network clients, or inherited shell/PG settings.
pg=$fixture/pg
work=$fixture/work
mkdir -p "$fixture/bin" "$pg"/{bin,include,lib,locale,share,extensions,sql/sub} "$work"
for cmd in awk bash cat chmod cp dirname find ln ls mkdir realpath rm sed sort; do
	ln -s "$(type -P "$cmd")" "$fixture/bin/$cmd"
done
# Multicall coreutils selects the applet by basename. Keep mktemp outside the stub PATH.
ln -s "$(type -P mktemp)" "$fixture/mktemp"
cat >"$fixture/bin/mktemp" <<'STUB'
#!/usr/bin/env bash
set -eu
# Keep even the scripts' absolute temporary templates inside this fixture.
if [[ $# == 2 && $1 == -d && ( $2 == /tmp/pgzx.XXXXXXXX || $2 == /tmp/pgzx-extension.XXXXXXXX ) ]]; then
	set -- -d "$FIXTURE/${2##*/}"
fi
exec "$FIXTURE/mktemp" "$@"
STUB
chmod +x "$fixture/bin/mktemp"
for cmd in pgenv pglocal; do
	ln -s "$repo/dev/bin/$cmd" "$fixture/bin/$cmd"
done
isolated() {
	env -i PATH="$fixture/bin" FIXTURE="$fixture" PRJ_ROOT="$work" PG_HOME="$pg" \
		PGZX_SOURCE_PG_CONFIG="$fixture/pg_config" "$@"
}
# Exercise pgbuild itself; only its expensive/external tool boundaries are fake.
cat >"$fixture/bin/pgbuild-stub" <<'STUB'
#!/usr/bin/env bash
set -eu
case ${0##*/} in
git)
	[[ $* == "clone --single-branch -b fixture-tag fixture-repo $WORKDIR/postgresql_src" ]]
	step=clone
	;;
meson)
	[[ $1 == setup && $2 == "$WORKDIR/postgresql_src/build" && $3 == "$WORKDIR/postgresql_src" ]]
	step=configure
	;;
ninja)
	[[ $1 == -C && $2 == "$WORKDIR/postgresql_src/build" ]]
	if [[ $# == 3 && $3 == install ]]; then step=install; else [[ $# == 2 ]]; step=build; fi
	;;
esac
printf '%s\n' "$step" >>"$FIXTURE/pgbuild-events"
if [[ $FAIL_STEP == "$step" ]]; then exit 7; fi
if [[ $step == clone ]]; then mkdir -p "$WORKDIR/postgresql_src"; fi
STUB
chmod +x "$fixture/bin/pgbuild-stub"
for cmd in git meson ninja; do
	ln -s pgbuild-stub "$fixture/bin/$cmd"
done
pgbuild_case() (
	local command=$1 fail_step=$2 want_status=$3 want_events=$4 status=0
	local -a args=()
	[[ $command == full ]] || args+=("$command")
	output=$fixture/pgbuild.log
	rm -rf -- "$fixture/pgbuild"
	: >"$fixture/pgbuild-events"
	isolated WORKDIR="$fixture/pgbuild" FAIL_STEP="$fail_step" "$repo/dev/bin/pgbuild" \
		--repo fixture-repo --branch fixture-tag "${args[@]}" >"$output" 2>&1 || status=$?
	[[ $status == "$want_status" ]] || fail "pgbuild $command ($fail_step) exited $status, wanted $want_status"
	[[ $(<"$fixture/pgbuild-events") == "$want_events" ]] || fail "pgbuild $command continued after $fail_step or skipped a stage"
)
for command in full clone configure build install; do
	if [[ $command == full ]]; then events=$'clone\nconfigure\nbuild\ninstall'; else events=$command; fi
	pgbuild_case "$command" '' 0 "$events"
done
events=''
for step in clone configure build install; do
	events=${events:+$events$'\n'}$step
	pgbuild_case full "$step" 7 "$events"
	pgbuild_case "$step" "$step" 7 "$step"
done
# A prior checkout (or even one hidden file) must never be treated as this tag.
for command in full clone; do
	for file in prior-tag .hidden; do
		rm -rf -- "$fixture/pgbuild"
		mkdir -p "$fixture/pgbuild/postgresql_src"
		printf 'another-release\n' >"$fixture/pgbuild/postgresql_src/$file"
		: >"$fixture/pgbuild-events"
		output=$fixture/pgbuild-nonempty.log
		args=()
		[[ $command == full ]] || args+=("$command")
		status=0
		isolated WORKDIR="$fixture/pgbuild" FAIL_STEP='' "$repo/dev/bin/pgbuild" \
			--repo fixture-repo --branch fixture-tag "${args[@]}" >"$output" 2>&1 || status=$?
		[[ $status == 1 && ! -s $fixture/pgbuild-events ]] || fail "pgbuild $command accepted nonempty source ($file)"
		[[ $(<"$fixture/pgbuild/postgresql_src/$file") == another-release &&
		$(find "$fixture/pgbuild" -type f | wc -l) == 1 ]] || fail "pgbuild modified nonempty source ($file)"
	done
done

cat >"$fixture/pg_config" <<'STUB'
#!/usr/bin/env bash
set -eu
case "$*" in
--version) printf 'PostgreSQL 19.0\n' ;;
--bindir) printf '%s/bin\n' "$PG_HOME" ;;
--includedir | --pkgincludedir | --includedir-server) printf '%s/include\n' "$PG_HOME" ;;
--libdir | --pkglibdir) printf '%s/lib\n' "$PG_HOME" ;;
--localedir) printf '%s/locale\n' "$PG_HOME" ;;
--sharedir) printf '%s/share-link\n' "$PG_HOME" ;;
*) exit 2 ;;
esac
STUB
chmod +x "$fixture/pg_config"

# An old relocation left links behind. Replacing them must not modify their targets.
ln -s share "$pg/share-link"
ln -s ../extensions "$pg/share/extension"
ln -s ../sql "$pg/share/other"
ln -s "$pg/sql" "$pg/extensions/nested"
ln -s missing.control "$pg/extensions/dangling.control"
ln -s sub/test.sql "$pg/sql/alias.sql"
ln -s missing.sql "$pg/sql/dangling.sql"
printf 'original\n' >"$pg/extensions/test.control"
printf 'SELECT 1;\n' >"$pg/sql/sub/test.sql"
chmod -R u-w "$pg/extensions" "$pg/sql"
dest=$fixture/local/19/share/postgresql/extension
mkdir -p "${dest%/*}" "$fixture/untouched"
printf 'untouched\n' >"$fixture/untouched/test.control"
ln -s "$fixture/untouched" "$dest"
output=$fixture/pglocal.log
for run in initial restart; do
	isolated pglocal "$fixture/local" >"$output" 2>&1 || fail "pglocal $run"
	[[ $(<"$fixture/untouched/test.control") == untouched && ! -e $fixture/untouched/sub &&
	! -e $fixture/untouched/nested ]] || fail "pglocal wrote through a prior destination link ($run)"
	[[ -L ${dest%/*}/other && ${dest%/*}/other -ef $pg/sql ]] || fail "unrelated directory alias was changed ($run)"
	[[ -d $dest && -z $(find "$dest" \( -type l -o ! -perm -u=w \) -print -quit) &&
	$(<"$dest/test.control") == original && $(<"$dest/nested/alias.sql") == 'SELECT 1;' &&
	! -e $dest/nested/dangling.sql ]] || fail "extension tree was not materialized and made writable ($run)"
	if [[ $run == initial ]]; then
		printf 'local\n' >"$dest/local.control"
		printf 'local edit\n' >"$dest/nested/alias.sql"
		rm -r -- "$dest/nested"
		ln -s "$fixture/untouched" "$dest/nested"
		# A real extension directory can still contain nested aliases.
		rm "$pg/share/extension"
		cp -a "$pg/extensions" "$pg/share/extension"
	fi
done
[[ $(<"$dest/local.control") == local && ! -e $pg/share/extension/local.control &&
$(<"$pg/sql/sub/test.sql") == 'SELECT 1;' ]] || fail 'restart lost a local install or wrote through a source link'

# Run real orchestration, one real example, and the real starter script.
example=examples/sqlfns/ci
starter=nix/templates/init
mkdir -p "$work/$example" "$work/$starter" "$work/src/testing/sql"
cp "$repo/$example/run.sh" "$work/$example/"
cp "$repo/$starter/"{test.sh,build.zig.zon} "$work/$starter/"
cp "$repo/src/testing/sql/pg19_shmem.sql" "$work/src/testing/sql/"
cat >"$fixture/bin/pg-zig-stub" <<'STUB'
#!/usr/bin/env bash
set -eu
PGHOST=${PGHOST:-} # The example's first build runs before CI selects its socket.
record() { printf '%s\n' "$1" >>"$FIXTURE/events"; }
case ${0##*/} in
initdb | pg_ctl)
	cluster=${2%/data}
	[[ $2 == "$cluster/data" && ( $cluster == "$FIXTURE"/pgzx.???????? || $cluster == "$FIXTURE"/pgzx-extension.???????? ) ]]
	;;
esac
case "${0##*/} $*" in
'postgres --version') printf 'postgres (PostgreSQL) %s\n' "$SERVER_VERSION" ;;
'initdb -D '*'-U postgres -A trust --no-sync')
	printf '%s\n' "$cluster" >>"$FIXTURE/clusters"
	mkdir -- "$2"
	;;
'pg_ctl -D '*' start')
	options="-c listen_addresses= -k $cluster -p 5432"
	case ${6% } in
	"$options") ;;
	"$options -c shared_preload_libraries=pgzx_unit") record preload ;;
	*) exit 2 ;;
	esac
	# The starter only calls pg_ctl to stop a server with a nonempty PID file.
	printf 'fixture postmaster\n' >"$2/postmaster.pid"
	;;
'pg_ctl -D '*'-m immediate stop' | 'pg_ctl -D '*'-m immediate -w stop')
	if [[ $2 == "$PGHOST/data" ]]; then record stop; else record starter-stop; fi
	if [[ $FAIL_STEP == stop ]]; then exit 1; fi
	rm -- "$2/postmaster.pid"
	;;
"zig build -freference-trace -p $PG_HOME install-unit") record install-unit ;;
"zig build -freference-trace -p $PG_HOME -Dtest-socket=$PGHOST unit") ;;
"zig build -freference-trace -p $PG_HOME unit") record unit ;;
"zig build -p $PG_HOME pg_regress --verbose") record regress ;;
"zig build -freference-trace -p $PG_HOME" | 'zig build pg_regress --verbose')
	[[ $PWD == "$FIXTURE/work/examples/sqlfns" ]]
	;;
"zig build -p $FIXTURE/pgzx-extension."????????"/pg/19 -Dtest-socket=$FIXTURE/pgzx-extension."????????" pg_regress")
	cluster=${4#-Dtest-socket=}
	[[ $PWD == "$PGHOST/starter" && $3 == "$cluster/pg/19" && -s $cluster/data/postmaster.pid ]]
	if [[ -v DESTDIR ]]; then
		printf 'Starter inherited DESTDIR\n' >&2
		exit 2
	fi
	record starter
	if [[ $FAIL_STEP == starter ]]; then
		mkdir -- "$cluster/regress"
		printf 'fixture starter regression diff\n' >"$cluster/regress/regression.diffs"
		exit 3
	fi
	;;
"psql -X -h $PGHOST -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -c CREATE DATABASE pgzx_reset_wait") ;;
"psql -X -h $PGHOST -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -f src/testing/sql/pg19_shmem.sql")
	[[ -s ${@: -1} ]]
	record shmem
	;;
'psql -X -U postgres -c CREATE EXTENSION IF NOT EXISTS sqlfns' | 'psql -X -U postgres -c DROP EXTENSION IF EXISTS sqlfns') ;;
*) printf 'Unexpected stub call: %s %s\n' "$0" "$*" >&2; exit 2 ;;
esac
STUB
chmod +x "$fixture/bin/pg-zig-stub"
for cmd in initdb pg_ctl postgres psql zig; do
	ln -s "$fixture/bin/pg-zig-stub" "$pg/bin/$cmd"
done

# Regression builds must replace the test-enabled library in the same prefix.
for example in char_count_zig pghostname_zig; do
	output=$fixture/$example.log
	: >"$fixture/events"
	for cmd in unit_tests regression_tests; do
		isolated PATH="$pg/bin:$fixture/bin" "$repo/examples/$example/ci/run.sh" "$cmd" >>"$output" 2>&1 || fail "$example $cmd did not use PG_HOME"
	done
	[[ $(<"$fixture/events") == $'unit\nregress' ]] || fail "missing unit or regression build for $example"
done

ci_case() (
	local version=$1 want_events=$2 fail_step=${3:-} status=0
	cd -- "$work"
	output=$fixture/ci-$version.log
	: >"$fixture/events"
	isolated SERVER_VERSION="$version" FAIL_STEP="$fail_step" bash "$repo/ci/run.sh" >"$output" 2>&1 || status=$?
	[[ $(<"$fixture/events") == "$want_events" ]] || fail "wrong fixtures or missing cluster stop ($version): $(<"$fixture/events")"
	if [[ $fail_step == stop ]]; then
		cluster=$(tail -n 1 "$fixture/clusters")
		[[ $status != 0 && -s $cluster/data/postmaster.pid ]] || fail 'CI ignored a failed stop or removed a live cluster'
		grep -Fq "$cluster" "$output" || fail 'CI did not report the retained cluster'
		return
	fi
	while IFS= read -r cluster; do
		[[ ! -e $cluster ]] || fail "cluster was not removed ($version): $cluster"
	done <"$fixture/clusters"
	if [[ $fail_step == starter ]]; then
		[[ $status == 1 ]] || fail "CI did not propagate the starter failure ($version)"
		grep -Fxq 'fixture starter regression diff' "$output" || fail "CI lost the starter diff ($version)"
	else
		[[ $status == 0 ]] || fail "CI exited $status ($version)"
	fi
)
pg19_events=$'install-unit\npreload\nshmem\nstarter\nstarter-stop\nstop'
ci_case 19.0-local "$pg19_events"
ci_case 19beta2-local "$pg19_events" starter
preload_events=$'install-unit\npreload\nstop'
ci_case 15.19 "$preload_events"
ci_case 18.6-local "$preload_events"
ci_case 18.6-local "$preload_events" stop
printf 'Shell regressions passed\n'
