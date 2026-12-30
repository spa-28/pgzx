#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
: "${PGZX_SOURCE_PG_CONFIG:?Run ./test.sh inside the Nix development shell}"
work=$(mktemp -d /tmp/pgzx-extension.XXXXXXXX)
cleanup() {
	if [[ -s $work/data/postmaster.pid ]]; then
		"$work/pg/default/bin/pg_ctl" -D "$work/data" -m immediate -w stop >&2 || {
			printf 'PostgreSQL did not stop; leaving %s\n' "$work" >&2
			return 1
		}
	fi
	rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

PG_CONFIG=$PGZX_SOURCE_PG_CONFIG pglocal "$work/pg"
prefix=$(realpath "$work/pg/default")
bin=$prefix/bin
# Nix supplies pg_config and PGXS separately from the server binaries.
export PG_CONFIG="$PGZX_SOURCE_PG_CONFIG" NIX_PGLIBDIR="$prefix/lib"
# Install into the disposable PostgreSQL prefix, not an inherited packaging stage.
unset DESTDIR PGHOSTADDR PGSERVICE

"$bin/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null
if ! "$bin/pg_ctl" -D "$work/data" -l "$work/postgres.log" -o "-c listen_addresses= -k $work -p 5432" -w start; then
	cat "$work/postgres.log" >&2
	exit 1
fi
zig build -p "$prefix" -Dtest-socket="$work" pg_regress || {
	status=$?
	if [[ -d $work/regress ]]; then
		reports=$(mktemp -d "$PWD/.regress.XXXXXXXX")
		cp -R -- "$work/regress/." "$reports"
		printf 'Regression output: %s\n' "$reports" >&2
	fi
	exit "$status"
}
