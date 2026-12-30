#!/usr/bin/env bash
# Modified by the spa-28/pgzx maintainers from xataio/pgzx.

#set -x
set -o pipefail

examples=(./examples/*)

fail() {
	echo "$1" >&2
	exit "${2:-1}"
}

build_example() {
	cwd=$(pwd)
	cd "$1" || return 1
	./ci/run.sh build || return 1
	cd "$cwd" || return 1
}

run_example() {
	cwd=$(pwd)
	cd "$1" || return 1
	./ci/run.sh || return 1
	cd "$cwd" || return 1
}

echo "Build and install extension"
eval "$(pgenv)"

# build examples
echo "${examples[@]}"
build_jobs=()
for example in "${examples[@]}"; do
	echo -e "\n\nBuild example $example"
	build_example "$example" &
	build_jobs+=($!)
done
for job in "${build_jobs[@]}"; do
	wait "$job" || fail "Failed to build example"
done

cleanup() {
	local status=$?
	if ((status != 0)) && [[ -f $cluster/server.log ]]; then
		cat "$cluster/server.log" >&2 || true
	fi
	if [[ -f $cluster/data/postmaster.pid ]] && ! pg_ctl -D "$cluster/data" -m immediate -w stop >&2; then
		printf 'PostgreSQL did not stop; leaving %s\n' "$cluster" >&2
		exit "$((status ? status : 1))"
	fi
	rm -rf -- "$cluster"
	if ((status == 0)); then
		echo "Isolated PostgreSQL tests passed"
	fi
}

start_cluster() {
	cluster=$(mktemp -d /tmp/pgzx.XXXXXXXX) || fail "Failed to create test directory"
	trap cleanup EXIT
	trap 'exit 1' TERM INT
	# Private sockets let examples keep the default port without listening on TCP.
	export PGHOST="$cluster" PGPORT=5432 PGDATABASE=postgres
	unset PGHOSTADDR PGSERVICE
	initdb -D "$cluster/data" -U postgres -A trust --no-sync || fail "Failed to initialize PostgreSQL"
	# run_unit scans server.log for the untranslated WARNING prefix.
	pg_ctl -D "$cluster/data" -l "$cluster/server.log" -o "-c listen_addresses= -k $cluster -p $PGPORT -c shared_preload_libraries=pgzx_unit -c lc_messages=C -c logging_collector=off" start || fail "Failed to start isolated PostgreSQL"
}

run_unit() {
	local status=0 scan_status=0
	PGZX_EXPECT_DISPOSABLE=$1 zig build -freference-trace -p "$PG_HOME" -Dtest-socket="$PGHOST" unit || status=$?
	# Check native ResourceOwner and SPI warnings, not the intentional libpq ERROR test.
	grep -E 'WARNING:[[:space:]]+(([[:alpha:]]+( context)? reference|temporary file|dynamic shared memory|(local )?buffer refcount) leak:|resource was not closed:|attempt to delete invalid SPITupleTable )' "$cluster/server.log" || scan_status=$?
	case $scan_status in
		0) ((status)) || status=1 ;;
		1) ;; # No resource warnings.
		*)
			printf 'Failed to read PostgreSQL resource warnings from %s\n' "$cluster/server.log" >&2
			((status)) || status=$scan_status
			;;
	esac
	return "$status"
}

pg_version=$(postgres --version) || fail "Failed to determine PostgreSQL version"
# All versions test shared state at startup. PG19 also tests a shared hash.
zig build -freference-trace -p "$PG_HOME" install-unit || fail "Failed to install shared memory fixtures"

# The documented manual unit target must also work without the server opt-in.
(
	unset PGZX_TEST_DISPOSABLE
	start_cluster
	run_unit off
) || fail "Manual unit run without server opt-in failed" "$?"

PGZX_TEST_DISPOSABLE=1 start_cluster
psql -X -h "$PGHOST" -p "$PGPORT" -U postgres -d postgres -v ON_ERROR_STOP=1 \
	-c 'CREATE DATABASE pgzx_reset_wait' || fail "Failed to create reconnect test database"

echo -e "\n\nRun pgzx unit tests:"
run_unit on || fail "Failed to run pgzx unit tests" "$?"

# PostgreSQL can append a build suffix immediately after the release/prerelease version.
is_pg19() {
	[[ $pg_version =~ ^"postgres (PostgreSQL) 19"(\.[0-9]|beta[0-9]|rc[0-9]|devel) ]]
}
if is_pg19; then
	psql -X -h "$PGHOST" -p "$PGPORT" -U postgres -d postgres -v ON_ERROR_STOP=1 \
		-f src/testing/sql/pg19_shmem.sql || fail "Failed to check PG19 shared hash create/attach"
fi

for example in "${examples[@]}"; do
	echo -e "\n\nRun example CI script $example"
	run_example "$example" || fail "Failed to run CI script for $example"
done

if is_pg19; then
	echo -e "\n\nTest the starter outside the repository"
	cp -R nix/templates/init "$cluster/starter" || fail "Failed to copy the starter"
	ln -s "$PWD" "$cluster/pgzx" || fail "Failed to link the pgzx checkout"
	# Use the source under test rather than downloading the default dependency on main.
	sed -i 's|\.url = .*|.path = "../pgzx",|' "$cluster/starter/build.zig.zon" || fail "Failed to set the starter dependency"
	# The starter must install into its own server even from a packaging shell.
	if ! DESTDIR="$cluster/starter-stage" "$cluster/starter/test.sh"; then
		# test.sh retains the diff inside the copy that CI is about to delete.
		for report in "$cluster/starter"/.regress.*/regression.diffs; do
			if [[ -s $report ]]; then
				cat -- "$report" >&2
			fi
		done
		fail "Standalone starter regressions failed"
	fi
fi
