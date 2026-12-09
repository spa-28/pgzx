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
	pg_ctl -D "$cluster/data" -m immediate stop >/dev/null 2>&1 || true
	rm -rf -- "$cluster"
}
trap cleanup EXIT
trap 'exit 1' TERM INT

# Examples use PostgreSQL's default port. A private Unix socket lets them
# keep that port without listening on TCP or sharing a local test server.
export PGHOST="$cluster" PGPORT=5432 PGDATABASE=postgres
unset PGHOSTADDR PGSERVICE
initdb -D "$cluster/data" -U postgres -A trust --no-sync || fail "Failed to initialize PostgreSQL"
pg_ctl -D "$cluster/data" -l "$cluster/server.log" -o "-c listen_addresses= -k $cluster -p $PGPORT" start || {
	cat "$cluster/server.log" >&2
	fail "Failed to start isolated PostgreSQL"
}

echo -e "\n\nRun pgzx unit tests:"
zig build -freference-trace -p "$PG_HOME" -Dtest-socket="$PGHOST" unit || fail "Failed to run pgzx unit tests"

for example in "${examples[@]}"; do
	echo -e "\n\nRun example CI script $example"
	run_example "$example" || fail "Failed to run CI script for $example"
done

echo "Success!"
