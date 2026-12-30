#!/usr/bin/env bash
# Use the actual SDK, but keep even Debian's out-of-prefix sharedir inside
# each disposable Zig stage. Preserve symlink spelling just as pgzx does.
stage_sdk() {
	local sdk bindir libdir
	sdk=$(command -v -- "${PG_CONFIG:-pg_config}")
	PGZX_STAGE_SDK=$(realpath -ms -- "$sdk")
	bindir=$("$PGZX_STAGE_SDK" --bindir)
	libdir=$("$PGZX_STAGE_SDK" --pkglibdir)
	PGZX_STAGE_PREFIX=$(dirname -- "$bindir")
	export PGZX_STAGE_SDK PGZX_STAGE_PREFIX
	module_subdir=$(realpath -ms --relative-to="$PGZX_STAGE_PREFIX" -- "$libdir")
	if [[ $module_subdir == .. || $module_subdir == ../* ]]; then module_subdir=lib; fi
	cat >"$1/pg_config" <<'EOF'
#!/usr/bin/env bash
set -eu
if [[ $1 == --sharedir ]]; then
	printf '%s/share\n' "$PGZX_STAGE_PREFIX"
else
	exec "$PGZX_STAGE_SDK" "$@"
fi
EOF
	chmod +x "$1/pg_config"
	export PG_CONFIG="$1/pg_config"
}
