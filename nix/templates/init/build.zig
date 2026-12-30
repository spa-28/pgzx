// Template adapted by the spa-28/pgzx maintainers from xataio/pgzx.
const std = @import("std");

// Load pgzx build support. The build utilities use pg_config to find all dependencies
// and provide functions go create and test extensions.
const PGBuild = @import("pgzx").Build;

pub fn build(b: *std.Build) void {
    comptime {
        if (@import("builtin").zig_version.order(.{ .major = 0, .minor = 17, .patch = 1 }) == .lt or
            !@hasField(PGBuild.PGRegressOptions, "output_dir"))
        {
            @compileError("This starter requires Zig 0.17.1 or newer and pgzx with PGRegressOptions.output_dir. " ++
                "See README.md to use the same pgzx checkout for nix develop and build.zig.zon.");
        }
    }

    // Project meta data
    const name = "my_extension";
    const version = PGBuild.ExtensionVersion{ .major = 0, .minor = 1 };

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Load the pgzx module and initialize the build utilities
    const dep_pgzx = b.dependency("pgzx", .{ .target = target, .optimize = optimize });
    const pgzx = dep_pgzx.module("pgzx");
    var pgbuild = PGBuild.create(b, .{ .target = target, .optimize = optimize });

    // Register the dependency with the build system
    // and add pgzx as module dependency.
    const ext = pgbuild.addInstallExtension(.{
        .name = name,
        .version = version,
        .root_source_file = b.path("src/main.zig"),
        .root_dir = ".",
    });
    ext.lib.root_module.addImport("pgzx", pgzx);
    b.getInstallStep().dependOn(ext.step);

    const regress = b.step("pg_regress", "Run regression tests on a disposable PostgreSQL instance");
    const socket = b.option([]const u8, "test-socket", "Private PostgreSQL Unix socket directory") orelse "";
    if (!std.fs.path.isAbsolute(socket) or std.mem.findScalar(u8, socket, ',') != null) {
        regress.dependOn(&b.addFail("Use ./test.sh to run regressions on a private PostgreSQL instance").step);
        return;
    }

    const extest = pgbuild.addRegress(.{
        .db_host = socket,
        .db_user = "postgres",
        .db_port = 5432,
        .root_dir = ".",
        .output_dir = b.pathJoin(&.{ socket, "regress" }),
        .scripts = &.{"hello"},
        .load_extensions = &.{name},
    });
    extest.removeEnvironmentVariable("PGHOSTADDR");
    extest.removeEnvironmentVariable("PGSERVICE");
    extest.step.dependOn(ext.step);
    regress.dependOn(&extest.step);
}
