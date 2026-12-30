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
--pgxs) printf '%s/pgxs/src/makefiles/pgxs.mk\n' "$root" ;;
--version) printf 'PostgreSQL 18.6\n' ;;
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
    const regress = pg.addRegress(.{ .root_dir = "fixtures", .output_dir = "reports", .scripts = &.{"probe"} });
    b.step("regress", "Check relative regression paths").dependOn(&regress.step);
    const Mode = enum { combined, sql_only, project_sql, lib_first, dir_first };
    const mode = b.option(Mode, "mode", "Select install API") orelse .combined;
    const version: PgBuild.ExtensionVersion = .{ .major = 1, .minor = 0 };
    if (mode == .combined) {
        b.step("install_extension", "Install both extensions").dependOn(b.getInstallStep());
        inline for (.{ "probe", "other" }) |name| {
            _ = pg.installExtension(.{
                .name = name,
                .version = version,
                .root_dir = ".",
                .root_source_file = b.path("probe.zig"),
                .extension_dir = if (std.mem.eql(u8, name, "probe")) "extension" else "other",
            });
        }
        return;
    }
    if (mode == .sql_only) return pg.installExtensionDir("extension");

    // Exercise Project's separate helpers without pulling in PostgreSQL bindings.
    const project = PgBuild.Project{
        .build = b, .pgbuild = pg, .deps = .{ .pgzx = b.createModule(.{}) },
        .config = .{ .name = "probe", .version = version, .root_dir = ".", .root_source_file = "probe.zig", .extension_dir = "extension" },
        .options = .{}, .includePaths = .empty, .libraryPaths = .empty, .cSourcesFiles = .empty,
    };
    const install = b.getInstallStep();
    if (mode == .lib_first) install.dependOn(&project.installExtensionLib().step);
    install.dependOn(&project.installExtensionDir().step);
    if (mode == .dir_first) install.dependOn(&project.installExtensionLib().step);
}
EOF
printf 'export fn probe() c_int { return 1; }\n' >probe.zig
printf "default_version = '1.0'\n" >extension/probe.control
printf 'SELECT 1;\n' >extension/probe--1.0.sql
printf 'original control\n' >original.control
printf 'original SQL\n' >original.sql
mkdir other
cp extension/probe.control other/other.control
cp original.control live/share/extension/probe.control
cp original.sql live/share/extension/probe--1.0.sql

for mode in combined lib_first dir_first; do
	if zig build -j4 -p "$work/live" -Dmode="$mode" >bad-install.log 2>&1; then
		printf '%s unexpectedly accepted a wrong module directory\n' "$mode" >&2
		exit 1
	fi
	if ! grep -qF 'PostgreSQL uses a separate module directory.' bad-install.log; then
		cat bad-install.log >&2
		exit 1
	fi
	cmp original.control live/share/extension/probe.control
	cmp original.sql live/share/extension/probe--1.0.sql
	test ! -e live/share/extension/other.control
	test ! -e live/lib/probe.so
	test ! -e modules/probe.so
done

for mode in sql_only project_sql; do
	cp original.control live/share/extension/probe.control
	cp original.sql live/share/extension/probe--1.0.sql
	zig build -p "$work/live" -Dmode="$mode"
	cmp extension/probe.control live/share/extension/probe.control
	cmp extension/probe--1.0.sql live/share/extension/probe--1.0.sql
	test ! -e live/lib/probe.so
	test ! -e modules/probe.so
done

zig build -p "$work/live" --prefix-lib-dir "$work/modules"
test -s modules/probe.so
zig build -p "$work/stage" install_extension
test -s stage/lib/probe.so
test -s stage/lib/other.so
cmp extension/probe.control stage/share/extension/probe.control
cmp extension/probe--1.0.sql stage/share/extension/probe--1.0.sql
# Legacy/manual installs must not gain the opt-in generator or rewrite their SQL.
if zig build sql -p "$work/stage" >unrequested-sql.log 2>&1; then
	printf 'Legacy install unexpectedly exposed a SQL generation step\n' >&2
	exit 1
fi
grep -qF 'no such step: sql' unrequested-sql.log
cmp extension/probe--1.0.sql stage/share/extension/probe--1.0.sql
# Relative regression paths belong to the build root, not the invocation directory.
mkdir -p child fixtures/{sql,expected} reports pgxs/src/test/regress
printf 'SELECT 1;\n' >fixtures/sql/probe.sql
printf '1\n' >fixtures/expected/probe.out
cat >pgxs/src/test/regress/pg_regress <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 == --inputdir && $3 == --outputdir && $5 == --expecteddir ]]
test -r "$2/sql/$7.sql"
cp "$6/expected/$7.out" "$4/result"
EOF
chmod +x pgxs/src/test/regress/pg_regress
(cd child && zig build regress)
cmp fixtures/expected/probe.out reports/result
printf 'PASS: SQL-only, split and staged installs; rejected installs preserve metadata; regression paths use build root\n'
