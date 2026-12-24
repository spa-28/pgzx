#!/usr/bin/env bash

#set -x
set -o pipefail

examples=(./examples/*)

fail() {
	echo "$1" >&2
	exit 1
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

echo -e "\n\nStart isolated PostgreSQL"
cluster=$(mktemp -d /tmp/pgzx.XXXXXXXX) || fail "Failed to create test directory"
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
		echo "Success!"
	fi
}
trap cleanup EXIT
trap 'exit 1' TERM INT

# Examples use PostgreSQL's default port. A private Unix socket lets them
# keep that port without listening on TCP or sharing a local test server.
export PGHOST="$cluster" PGPORT=5432 PGDATABASE=postgres
unset PGHOSTADDR PGSERVICE
initdb -D "$cluster/data" -U postgres -A trust --no-sync || fail "Failed to initialize PostgreSQL"
pg_version=$(postgres --version) || fail "Failed to determine PostgreSQL version"
# All versions test shared state at startup. PG19 also tests a shared hash.
zig build -freference-trace -p "$PG_HOME" install-unit || fail "Failed to install shared memory fixtures"
PGZX_TEST_DISPOSABLE=1 pg_ctl -D "$cluster/data" -l "$cluster/server.log" -o "-c listen_addresses= -k $cluster -p $PGPORT -c shared_preload_libraries=pgzx_unit" start || fail "Failed to start isolated PostgreSQL"
psql -X -h "$PGHOST" -p "$PGPORT" -U postgres -d postgres -v ON_ERROR_STOP=1 \
	-c 'CREATE DATABASE pgzx_reset_wait' || fail "Failed to create reconnect test database"

echo -e "\n\nRun pgzx unit tests:"
zig build -freference-trace -p "$PG_HOME" -Dtest-socket="$PGHOST" unit || fail "Failed to run pgzx unit tests"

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
