#!/usr/bin/env bash
set -euo pipefail

repo=$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")/..")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd -- "$work"

mkdir -p include modules live/{bin,share/extension} extension
cp -- "$repo/src/pgzx/build.zig" pgbuild.zig

# Use a real Zig installation graph and a synthetic split PostgreSQL layout.
# No server, PostgreSQL headers, or existing installation is needed.
cat >pg_config <<'EOF'
#!/usr/bin/env bash
set -eu
root=${0%/*}
case $1 in
--bindir) printf '%s/live/bin\n' "$root" ;;
--includedir-server) printf '%s/include\n' "$root" ;;
--pkglibdir) printf '%s/modules\n' "$root" ;;
--sharedir) printf '%s/live/share\n' "$root" ;;
*) exit 64 ;;
esac
EOF
chmod +x pg_config
unset DESTDIR NIX_PGLIBDIR
export PG_CONFIG="$work/pg_config"

cat >build.zig <<'EOF'
const std = @import("std");
const PgBuild = @import("pgbuild.zig");

pub fn build(b: *std.Build) void {
    const pg = PgBuild.create(b, .{ .target = b.standardTargetOptions(.{}), .optimize = .Debug });
    if (b.option(bool, "sql-only", "Install metadata without a library") orelse false) {
        pg.installExtensionDir("extension");
    } else {
        _ = pg.installExtension(.{
            .name = "probe",
            .version = .{ .major = 1, .minor = 0 },
            .root_dir = ".",
            .root_source_file = b.path("probe.zig"),
        });
    }
}
EOF
printf 'export fn probe() c_int { return 1; }\n' >probe.zig
printf "default_version = '1.0'\n" >extension/probe.control
printf 'SELECT 1;\n' >extension/probe--1.0.sql
printf 'original control\n' >original.control
printf 'original SQL\n' >original.sql
cp original.control live/share/extension/probe.control
cp original.sql live/share/extension/probe--1.0.sql

if zig build -j4 -p "$work/live" >bad-install.log 2>&1; then
	printf 'Combined install unexpectedly accepted a wrong module directory\n' >&2
	exit 1
fi
if ! grep -qF 'PostgreSQL uses a separate module directory.' bad-install.log; then
	cat bad-install.log >&2
	exit 1
fi
cmp original.control live/share/extension/probe.control
cmp original.sql live/share/extension/probe--1.0.sql
test ! -e live/lib/probe.so
test ! -e modules/probe.so

zig build -p "$work/live" -Dsql-only=true
cmp extension/probe.control live/share/extension/probe.control
cmp extension/probe--1.0.sql live/share/extension/probe--1.0.sql
test ! -e live/lib/probe.so
test ! -e modules/probe.so

zig build -p "$work/live" --prefix-lib-dir "$work/modules"
test -s modules/probe.so
zig build -p "$work/stage"
test -s stage/lib/probe.so
cmp extension/probe.control stage/share/extension/probe.control
cmp extension/probe--1.0.sql stage/share/extension/probe--1.0.sql
printf 'PASS: SQL-only, split and staged installs; rejected install leaves existing files intact\n'
