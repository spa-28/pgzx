#!/usr/bin/env bash
set -euo pipefail

repo=$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")/..")
work=$(mktemp -d "${TMPDIR:-/tmp}/pgzx-package.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
unset DESTDIR ZIG_LOCAL_CACHE_DIR ZIG_PKG_DIR
export ZIG_GLOBAL_CACHE_DIR="$work/global"

# Keep the fixture's SQL install inside the stage even when the SDK's
# sharedir is outside the prefix inferred from bindir (e.g. Debian).
sdk=$(command -v -- "${PG_CONFIG:-pg_config}")
PGZX_PACKAGE_SDK=$(realpath -ms -- "$sdk")
export PGZX_PACKAGE_SDK
bindir=$("$PGZX_PACKAGE_SDK" --bindir)
libdir=$("$PGZX_PACKAGE_SDK" --pkglibdir)
PGZX_PACKAGE_PREFIX=$(dirname -- "$bindir")
export PGZX_PACKAGE_PREFIX
module_subdir=$(realpath -ms --relative-to="$PGZX_PACKAGE_PREFIX" -- "$libdir")
if [[ $module_subdir == .. || $module_subdir == ../* ]]; then module_subdir=lib; fi
cat >"$work/pg_config" <<'EOF'
#!/usr/bin/env bash
set -eu
if [[ $1 == --sharedir ]]; then
	printf '%s/share\n' "$PGZX_PACKAGE_PREFIX"
else
	exec "$PGZX_PACKAGE_SDK" "$@"
fi
EOF
chmod +x "$work/pg_config"
export PG_CONFIG="$work/pg_config"

# Exercise the checkout's package filter without fetching a published revision.
# Include a top-level directory just like a forge-generated source archive.
cd "$repo"
git ls-files -z | tar -czf "$work/source.tar.gz" --transform='s,^,pgzx/,' --null -T -
cd "$work"
mkdir first second
cp -R "$repo/nix/templates/init/"{build.zig,extension,src} first/
cp -R first/. second/
# Zig 0.17.1 can leave the starter's existing URL-only entry without a hash.
sed '/^[[:space:]]*\.pgzx = \.[{]/,/^[[:space:]]*},/d' "$repo/nix/templates/init/build.zig.zon" >first/build.zig.zon
(cd first && zig fetch --save "file://$work/source.tar.gz")

# Only the saved manifest and the global cache are shared. No fallback download.
mv source.tar.gz offline.tar.gz
cp first/build.zig.zon second/
cd second
zig build --fetch -j4
for file in build.zig.zon LICENSE README.md; do
	cmp "$repo/$file" zig-pkg/pgzx-*/"$file"
done
zig build -j4 -p "$work/stage" "$@"
test -s "$work/stage/$module_subdir/my_extension.so"
test -s "$work/stage/share/extension/my_extension.control"
printf 'PASS: zig fetch --save and offline starter build from a shared package cache\n'
