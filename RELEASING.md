# Merging and releasing pgzx

Release **spa-28/pgzx**, not its upstream repository. The [Check workflow](.github/workflows/check.yaml) tests PRs targeting `main`, pushes to `main` and matching `v*.*.*` tags. It does **not** create a GitHub Release. A merge, a tag and a release are three separate decisions.

## Before merging

- Set the library version in the root [`build.zig.zon`](build.zig.zon) before the final PR checks. Use `X.Y.Z` in the manifest and `vX.Y.Z` for the tag. The `pgzx_unit` version in `build.zig`, the starter and the examples belong to separate extensions.
- Keep the fork's Zig fingerprint unchanged across releases. Version `0.4.0` introduces this identity; users upgrading from upstream or earlier builds must [refresh the dependency](README.md#add-pgzx-to-a-zig-project). Check `.minimum_zig_version` against the toolchain tested in CI.
- Keep `build.zig.zon`, `LICENSE`, `README.md` and the build inputs in `.paths`. Without the manifest a second project can lose the package identity when loading the shared cache. Preserve applicable upstream notices and clearly mark modified files as required by [Apache 2.0, sections 4 and 6](LICENSE). Identify the fork in the release title and notes.
- Review inherited files with `git diff --name-status --find-renames v0.3.0` and check for rewritten or moved sources too. Use the upstream baseline, not just the PR base. A changelog does not replace the per-file modification notices in section 4(b). Review generated artifacts separately. Retain the [Zig license](docs/LICENSE-Zig) for the bundled standard library and the [PostgreSQL notice](docs/COPYRIGHT-PostgreSQL) for the translated server headers. Recheck third-party notices whenever regenerating or distributing the reference.
- Finalize the [changelog](CHANGELOG.md) for the release, replacing `Unreleased` with the release date only when scheduled. Update the [migration guide](README.md#migration-guide), roadmap and PG19 documentation snapshot as needed. Run `bash ci/test-package.sh` in the development shell. Each PostgreSQL CI job runs this check against the checkout: `zig fetch --save` imports a local source archive, then a second starter builds from the shared Zig cache with the archive unavailable. A `.path` build alone does not check the package filter. Use disposable databases for regression tests.
- Review the full diff against `main`. Include the supported Zig/PostgreSQL versions, user-facing changes and migration requirements in the PR description. Do not commit local package caches or planning files.

## Merge the reviewed commit

The commands below are for a maintainer using Bash. Replace the example values and run each stage separately. Stop on any failed command, missing check or unexpected SHA. Verify that `origin` points to `spa-28/pgzx`, not `xataio/pgzx`.

```bash
repo=spa-28/pgzx
pr=6
version=0.4.0
tag=v$version
git remote get-url --push origin
gh pr view "$pr" -R "$repo" --json baseRefName,headRefOid,isDraft,mergeable,reviewDecision
reviewed=$(gh pr view "$pr" -R "$repo" --json headRefOid --jq .headRefOid)
git fetch origin main
# Run from the local branch containing the PR head.
test "$(git rev-parse HEAD)" = "$reviewed" && git diff --stat "FETCH_HEAD...$reviewed"
```

Confirm that `main` is the base and `reviewed` is the exact SHA you reviewed. If the PR is a draft, mark it ready with `gh pr ready "$pr" -R "$repo"`. Wait for review and all **six** checks: Commit checks and PostgreSQL 15, 16, 17, 18 and 19. A new push requires another review of the delta and fresh checks.

```bash
gh pr checks "$pr" -R "$repo" --watch
```

Use a merge commit to preserve the feature commits. The SHA guard refuses a different PR head. Do not bypass repository rules.

```bash
gh pr merge "$pr" -R "$repo" --merge --match-head-commit "$reviewed"
```

## Tag only after the main build passes

```bash
merged=$(gh pr view "$pr" -R "$repo" --json mergeCommit --jq .mergeCommit.oid)
git fetch origin main
test "$(git rev-parse FETCH_HEAD)" = "$merged"
git show "$merged:build.zig.zon"
gh run list -R "$repo" --workflow check.yaml --event push --commit "$merged" \
  --json databaseId,headBranch,headSha,status,conclusion
```

Check that the manifest says `X.Y.Z` and the `main` run for `merged` succeeded. If `main` moved, stop and decide which tested commit to release. Use the run ID with `gh run watch RUN_ID -R "$repo" --exit-status` if necessary. Check local and remote tags; both listings below must be empty for the proposed tag.

```bash
git tag --list "$tag"
git ls-remote --tags origin "refs/tags/$tag"
```

Create an annotated tag on the **merge SHA**, not the feature branch or your current checkout. Never move a published tag.

```bash
git tag -a "$tag" "$merged" -m "spa-28/pgzx $tag"
git push origin "refs/tags/$tag"
```

## Verify the Git dependency and publish

Run the `gh run list` command again. The tag and `main` runs can share a SHA; verify that the **tag** run also passed. Consumers fetch the Git tag directly. No custom archive, release asset or hand-written Zig hash is needed.

From the repository root in the development shell, test the published tag with an isolated cache. Use the starter from the reviewed commit, not a local `.path`. Remove the starter's URL-only entry in the temporary copy so Zig 0.17.1 writes both the URL and the hash.

```bash
test "$(git rev-parse "$tag^{commit}")" = "$merged"
work=$(mktemp -d)
git archive "$merged" nix/templates/init | tar -xf - -C "$work"
(
  set -eu
  export ZIG_GLOBAL_CACHE_DIR="$work/global"
  cd "$work/nix/templates/init"
  sed -i '/^[[:space:]]*\.pgzx = \.[{]/,/^[[:space:]]*},/d' build.zig.zon
  zig fetch --save "git+https://github.com/$repo.git#$tag"
  grep -F "#$merged\"" build.zig.zon
  zig build --fetch
  test -f zig-pkg/pgzx-*/build.zig.zon
)
```

Check that the saved URL pins the merge SHA and the hash starts with `pgzx-X.Y.Z-`. Test the [consumer instructions](README.md#getting-started) with the matching Nix input `github:spa-28/pgzx/vX.Y.Z` and run the starter's `./test.sh` on a disposable database. Include the fork identity, breaking changes, migration link, toolchain matrix and `zig fetch --save` command in the release notes.

```bash
notes="../pgzx-$tag-notes.md"
test -s "$notes" && gh release create "$tag" -R "$repo" --verify-tag \
  --title "$repo $tag" --notes-file "$notes"
gh release view "$tag" -R "$repo" --json tagName,isDraft,isPrerelease,url
```

If a published tag needs a code fix, prepare a new version and repeat the checks instead of replacing its contents.
