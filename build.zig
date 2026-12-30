// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");

pub const Build = @import("src/pgzx/build.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    var pgbuild = Build.create(b, .{
        .target = target,
        .optimize = optimize,
    });

    const steps = .{
        .docs = b.step("docs", "Generate documentation"),
        .serve_docs = b.step("serve_docs", "Docs HTTP server http://127.0.0.1:8080/#docs"),

        // Unit tests installer target
        // Optionally build and install the extension, so we can hook up with t a debugger and run tests manually.
        .install_unit = b.step("install-unit", "Install unit tests extension (for manual testing)"),

        .unit = b.step("unit", "Run pgzx unit tests"),
    };

    // pgzx_pgsys module: C bindings to Postgres
    const pgzx_pgsys = blk: {
        // Translate the Postgres headers once; the module wraps the result.
        const translate_c = b.addTranslateC(.{
            .root_source_file = b.path("./src/pgzx/c/include/headers.h"),
            .target = target,
            .optimize = optimize,
        });

        // Postgres headers first: PG headers included from subdirectories
        // (e.g. storage/bufpage.h including "varatt.h") must resolve to the
        // real files, with our c/include shims only as a fallback (PG15 has
        // no server varatt.h at all).
        translate_c.addIncludePath(.{
            .cwd_relative = pgbuild.getIncludeServerDir(),
        });

        // Internal C headers (libpqsrv.h re-export, varatt.h PG15 shim)
        translate_c.addIncludePath(b.path("./src/pgzx/c/include/"));

        // Postgres Headers
        translate_c.addIncludePath(.{
            .cwd_relative = pgbuild.getIncludeDir(),
        });

        // Host C headers: libpq-be.h pulls in openssl/ssl.h and gssapi.h.
        // translate-c does not add the system include dirs on its own.
        addNixSystemIncludePaths(b, translate_c);

        // The multiarch dir is where Debian keeps opensslconf.h.
        translate_c.addIncludePath(.{
            .cwd_relative = "/usr/include",
        });
        translate_c.addIncludePath(.{
            .cwd_relative = "/usr/include/x86_64-linux-gnu",
        });

        const module = translate_c.addModule("pgzx_pgsys");

        // Internal C headers
        module.addIncludePath(b.path("./src/pgzx/c/include/"));
        addNixSystemIncludePaths(b, module);

        // Native C wrappers, propagated with the bindings to downstream modules.
        module.addCSourceFiles(.{
            .files = &[_][]const u8{
                "./src/pgzx/c/libpqsrv.c",
                "./src/pgzx/c/tuple.c",
                "./src/pgzx/c/network.c",
                "./src/pgzx/c/named.c",
            },
            .flags = &[_][]const u8{
                "-I", pgbuild.getIncludeDir(),
                "-I", pgbuild.getIncludeServerDir(),
            },
        });
        // Explicit path: for a non-native target (e.g. -Dtarget with a pinned
        // glibc) zig does not search system library dirs, so "pq" would not
        // be found via the native strategy.
        module.addLibraryPath(.{
            .cwd_relative = pgbuild.getLibDir(),
        });
        module.linkSystemLibrary("pq", .{});

        break :blk module;
    };

    // codegen
    // The codegen produces Zig files that are imported as modules by pgzx.
    const node_tags_src = blk: {
        const tool_module = b.createModule(.{
            .root_source_file = b.path("./tools/gennodetags/main.zig"),
            .target = b.graph.host,
            // Reflected externs (e.g. MainLWLockArray) would otherwise appear as
            // unresolved references in the host tool's debug info, not its code.
            .strip = true,
            .link_libc = true,
        });
        // The generator only reflects on declarations, not the PostgreSQL libraries.
        tool_module.addImport("pgzx_pgsys", b.createModule(.{
            .root_source_file = pgzx_pgsys.root_source_file,
            .target = b.graph.host,
        }));

        const tool = b.addExecutable(.{
            .name = "gennodetags",
            .root_module = tool_module,
        });

        const tool_step = b.addRunArtifact(tool);
        break :blk tool_step.addOutputFileArg("nodetags.zig");
    };
    b.addNamedLazyPath("gen_node_tags", node_tags_src);

    // pgzx: main project module.
    // This module re-exports pgzx_pgsys, other generated modules, and utility functions.
    const pgzx = blk: {
        const module = b.addModule("pgzx", .{
            .root_source_file = b.path("./src/pgzx.zig"),
            .target = target,
            .optimize = optimize,
        });
        module.addImport("pgzx_pgsys", pgzx_pgsys);
        module.addAnonymousImport("gen_node_tags", .{
            .root_source_file = node_tags_src,
            .imports = &.{
                .{ .name = "pgzx_pgsys", .module = pgzx_pgsys },
            },
        });

        break :blk module;
    };

    // docs step
    {
        // Install generated docs under the chosen prefix, leaving the checked-in site alone.
        const obj = b.addObject(.{
            .name = "docs",
            .root_module = pgzx,
        });
        const generated_docs = obj.getEmittedDocs();
        const install_docs = b.addInstallDirectory(.{
            .source_dir = generated_docs,
            .install_dir = .prefix,
            .install_subdir = "share/pgzx/docs",
        });
        steps.docs.dependOn(&install_docs.step);

        const serve_docs = b.addSystemCommand(&.{
            "python3", "-m", "http.server", "8080", "--bind", "127.0.0.1", "--directory",
        });
        serve_docs.addDirectoryArg(generated_docs);
        steps.serve_docs.dependOn(&serve_docs.step);
    }

    // Unit test extension
    const test_ext = blk: {
        const test_options = b.addOptions();
        test_options.addOption(bool, "testfn", true);

        const tests = pgbuild.addInstallExtension(.{
            .name = "pgzx_unit",
            .version = .{ .major = 0, .minor = 1 },
            .root_source_file = b.path("src/testing.zig"),
            .root_dir = "src/testing",
            .link_libc = true,
            .link_allow_shlib_undefined = true,
        });
        tests.lib.root_module.addOptions("build_options", test_options);

        tests.lib.root_module.addIncludePath(b.path("./src/pgzx/c/include/"));

        tests.lib.root_module.addImport("pgzx_pgsys", pgzx_pgsys);
        tests.lib.root_module.addImport("pgzx", pgzx);
        tests.lib.root_module.addAnonymousImport("gen_node_tags", .{
            .root_source_file = node_tags_src,
            .imports = &.{
                .{ .name = "pgzx_pgsys", .module = pgzx_pgsys },
            },
        });

        steps.install_unit.dependOn(tests.step);

        break :blk tests;
    };

    // Do not run pg_regress against libpq's default server: it recreates its test database.
    const test_socket = b.option([]const u8, "test-socket", "Private PostgreSQL Unix socket directory for unit tests") orelse "";
    if (!std.fs.path.isAbsolute(test_socket) or std.mem.findScalar(u8, test_socket, ',') != null) {
        steps.unit.dependOn(&b.addFail("unit requires -Dtest-socket=<private PostgreSQL socket directory>; ci/run.sh creates one").step);
        return;
    }

    const psql_run_tests = pgbuild.addRunTests(.{
        .name = "pgzx_unit",
        .db_user = "postgres",
        .db_host = test_socket,
        .db_name = "postgres",
    });
    const regress = pgbuild.addRegress(.{
        .db_user = "postgres",
        .db_host = test_socket,
        .db_name = "pgzx_regression",
        .root_dir = "src/testing",
        .scripts = &.{ "fmgr", "guc" },
    });
    for ([_]*std.Build.Step.Run{ psql_run_tests, regress }) |runner| {
        runner.removeEnvironmentVariable("PGHOSTADDR");
        runner.removeEnvironmentVariable("PGSERVICE");
        runner.step.dependOn(test_ext.step);
        steps.unit.dependOn(&runner.step);
    }
}

fn addNixSystemIncludePaths(b: *std.Build, target: anytype) void {
    const cflags = b.graph.environ_map.get("NIX_CFLAGS_COMPILE") orelse return;
    var args = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
    while (args.next()) |arg| {
        const prefix = "-isystem";
        const path = if (std.mem.eql(u8, arg, prefix))
            args.next() orelse @panic("-isystem is missing its path")
        else if (std.mem.startsWith(u8, arg, prefix) and arg.len > prefix.len)
            arg[prefix.len..]
        else
            continue;
        target.addSystemIncludePath(.{ .cwd_relative = path });
    }
}
