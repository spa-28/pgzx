My Extension
============

*Template adapted by the spa-28/pgzx maintainers from xataio/pgzx.*

## Development

The starter requires Zig 0.17.1 or newer and pgzx with `PGRegressOptions.output_dir`. The shell follows the selected pgzx flake's default PostgreSQL version (currently PostgreSQL 18).

### Using a local pgzx checkout

If you generated this project from an unmerged pgzx checkout, use that same checkout for both Nix and Zig. For example, with the extension at `/work/my_extension` and pgzx at `/work/pgzx`, replace the `.pgzx` entry in `build.zig.zon` with:

```zig
.pgzx = .{ .path = "../pgzx" },
```

Adjust the path relative to `build.zig.zon`. A local `.path` replaces both `.url` and `.hash`; Zig reads the checkout directly without a hash. From the extension directory, enter its development shell with the matching pgzx flake:

```sh
nix develop --override-input pgzx path:/work/pgzx
```

Use this override each time you enter the shell while using the local Zig dependency.

### Using pgzx `main`

Once the compatible changes reach `main`, use the original archive `.url` instead of `.path` in `build.zig.zon` and enter the shell with `nix develop`. If `flake.lock` already pins an older pgzx, run `nix flake update pgzx` first. In the shell, run `zig build` with no `.hash` and copy the complete hash Zig suggests into `build.zig.zon`. When updating pgzx later, refresh the Nix input and the Zig hash together.

### Running tests

After setting up the shell and Zig dependency above, run `./test.sh` from the Nix development shell. It builds and installs the extension into a temporary PostgreSQL installation, runs the `sql/hello.sql` regression, and stops the socket-only server even if the test fails. No existing database is needed. On failure, the script prints the path to a per-run `.regress.*` directory containing the regression output, including `regression.diffs` when PostgreSQL reports a mismatch.

### Running a persistent development instance

1. Relocate the postgres installation into our development environment and create a database.

```
$ pglocal && pginit
```

2. Start the local postgres development server

```
$ pgstart
```

3. Compile and install the extension into the development server

```
$ zig build -freference-trace -p $PG_HOME
...

$ psql -U postgres -c 'CREATE EXTENSION my_extension'
```

4. Verify extension is working

```
$ psql -U postgres -c 'SELECT hello()'
```

5. Stop development server

```
$ pgstop
```
