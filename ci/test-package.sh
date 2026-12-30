#!/usr/bin/env bash
set -euo pipefail

repo=$(realpath -- "$(dirname -- "${BASH_SOURCE[0]}")/..")
work=$(mktemp -d "${TMPDIR:-/tmp}/pgzx-package.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
unset DESTDIR ZIG_LOCAL_CACHE_DIR ZIG_PKG_DIR
export ZIG_GLOBAL_CACHE_DIR="$work/global"

# shellcheck source=/dev/null
source "$repo/ci/stage-sdk.sh"
stage_sdk "$work"
: "${module_subdir:?stage_sdk must set the module directory}"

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
