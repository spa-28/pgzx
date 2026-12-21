const std = @import("std");

const Step = std.Build.Step;
const LazyPath = std.Build.LazyPath;
const AddCSourceFilesOptions = std.Build.Module.AddCSourceFilesOptions;

const Build = @This();

std_build: *std.Build,
paths: Paths,
options: struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
},
debug: DebugOptions,
split_layout_check: ?*Step = null,
// Each Project owns a Build shared by its value copies. Only pair Project
// installs; the standalone SQL helpers must not require a library directory.
project_install: union(enum) {
    pending_dirs: std.ArrayList(*Step),
    checked: *Step,
} = .{ .pending_dirs = .empty },

modules: struct {
    builder: *Build = undefined,

    const Self = @This();

    fn loadModule(mods: Self, name: []const u8) *std.Build.Module {
        const dep = mods.builder.std_build.dependency("pgzx", mods.builder.options);
        return dep.module(name);
    }

    pub fn pgzx(mods: Self) *std.Build.Module {
        return mods.loadModule("pgzx");
    }

    pub fn pgsys(mods: Self) *std.Build.Module {
        return mods.loadModule("pgsys");
    }
},

// We use project to collect common build optoins and resources.
//
// When creating the docs or build and install steps, `Compile` step is
// directly configured to emit these kind of resources. Because we do not
// always want to emit everything we are forced to create separate `Compile`
// step instances for the different commands we want to run. The `Project`
// struct helps us to create properly configured resources, including
// dependencies.
//
pub const Project = struct {
    pgbuild: *Build,
    build: *std.Build,
    deps: struct {
        pgzx: *std.Build.Module,
    },
    options: std.StringArrayHashMapUnmanaged(*Step.Options),
    config: Config,

    // C support
    includePaths: std.ArrayList(LazyPath),
    libraryPaths: std.ArrayList(LazyPath),
    cSourcesFiles: std.ArrayList(AddCSourceFilesOptions),

    pub const Config = struct {
        name: []const u8,
        version: ExtensionVersion,

        root_dir: []const u8,
        root_source_file: ?[]const u8 = null,

        extension_dir: ?[]const u8 = null,
    };

    pub fn init(b: *std.Build, c: Config) Project {
        const pgbuild = Build.create(b, .{
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
            .debug = .{
                .pg_config = false,
                .extension_lib = false,
            },
        });

        var proj_config = c;
        if (c.root_source_file == null) {
            const file_name = std.fmt.allocPrint(b.allocator, "{s}.zig", .{c.name}) catch unreachable;
            const src: []u8 = std.fs.path.join(b.allocator, &[_][]const u8{ c.root_dir, file_name }) catch unreachable;
            proj_config.root_source_file = src;
        }
        if (c.extension_dir == null) {
            proj_config.extension_dir = "./extension/";
        }

        return Project{
            .build = b,
            .pgbuild = pgbuild,
            .deps = .{
                .pgzx = pgbuild.modules.pgzx(),
            },
            .config = proj_config,
            .options = std.StringArrayHashMapUnmanaged(*Step.Options){},
            .includePaths = std.ArrayList(LazyPath).empty,
            .libraryPaths = std.ArrayList(LazyPath).empty,
            .cSourcesFiles = std.ArrayList(AddCSourceFilesOptions).empty,
        };
    }

    pub fn extensionLib(proj: Project) *Step.Compile {
        const lib = proj.pgbuild.addExtensionLib(.{
            .name = proj.config.name,
            .version = proj.config.version,
            .root_dir = proj.config.root_dir,
            .root_source_file = proj.build.path(proj.config.root_source_file.?),
        });
        var mod = lib.root_module;
        mod.addImport("pgzx", proj.deps.pgzx);

        var it = proj.options.iterator();
        while (it.next()) |kv| {
            mod.addOptions(kv.key_ptr.*, kv.value_ptr.*);
        }

        for (proj.includePaths.items) |path| {
            mod.addIncludePath(path);
        }
        for (proj.libraryPaths.items) |path| {
            mod.addLibraryPath(path);
        }
        for (proj.cSourcesFiles.items) |options| {
            mod.addCSourceFiles(options);
        }

        return lib;
    }

    pub fn installExtensionLib(proj: Project) *Step.InstallFile {
        const b = proj.pgbuild;
        const lib = b.addInstallExtensionLibArtifact(proj.extensionLib(), proj.config.name);
        if (b.split_layout_check) |check| {
            if (b.project_install == .pending_dirs) {
                for (b.project_install.pending_dirs.items) |dir| dir.dependOn(check);
                b.project_install = .{ .checked = check };
            }
        }
        return lib;
    }

    pub fn installExtensionDir(proj: Project) *Step.InstallDir {
        const b = proj.pgbuild;
        const dir = b.addInstallExtensionDir(proj.config.extension_dir.?);
        switch (b.project_install) {
            .pending_dirs => |*dirs| dirs.append(proj.build.allocator, &dir.step) catch @panic("OOM"),
            .checked => |check| dir.step.dependOn(check),
        }
        return dir;
    }

    pub fn addOptions(proj: *Project, module_name: []const u8, options: *Step.Options) void {
        proj.options.put(proj.build.allocator, module_name, options) catch unreachable;
    }

    pub fn addIncludePath(proj: *Project, path: LazyPath) void {
        proj.includePaths.append(proj.build.allocator, path) catch unreachable;
    }

    pub fn addLibraryPath(proj: *Project, path: LazyPath) void {
        proj.libraryPaths.append(proj.build.allocator, path) catch unreachable;
    }

    pub fn addCSourceFiles(proj: *Project, options: AddCSourceFilesOptions) void {
        proj.cSourcesFiles.append(proj.build.allocator, options) catch unreachable;
    }
};

pub const DebugOptions = struct {
    pg_config: bool = false,
    extension_dir: bool = false,
    extension_lib: bool = false,
};

const Paths = struct {
    cwd: ?[]const u8 = null,
    bin_dir: ?[]const u8 = null,
    lib_dir: ?[]const u8 = null,
    pg_home: ?[]const u8 = null,
    include_dir: ?[]const u8 = null,
    include_server_dir: ?[]const u8 = null,
    package_lib_dir: ?[]const u8 = null,
    shared_dir: ?[]const u8 = null,
    extension_dir: ?[]const u8 = null,
    pg_regress_path: ?[]const u8 = null,
    psql_path: ?[]const u8 = null,
};

pub const ExtensionVersion = struct {
    major: u32,
    minor: u32,
};

pub const InstallExtension = struct {
    lib: *Step.Compile,
    extension_dir: *Step.InstallDir,
    step: *Step,

    pub const Options = struct {
        // plugin opts
        name: []const u8,
        version: ExtensionVersion,

        // paths
        root_dir: ?[]const u8 = null,
        root_source_file: ?LazyPath = null,
        extension_dir: ?[]const u8 = null,

        // shared library options
        target: ?std.Build.ResolvedTarget = null,
        optimize: ?std.builtin.OptimizeMode = null,
        single_threaded: bool = true,
        link_libc: bool = true,
        link_allow_shlib_undefined: bool = true,
    };

    pub fn create(b: *Build, options: Options) *InstallExtension {
        const root_dir = options.root_dir orelse
            b.std_build.pathJoin(&[_][]const u8{ "src/", options.name });

        const lib = b.addExtensionLib(.{
            .name = options.name,
            .version = options.version,
            .root_dir = root_dir,
            .root_source_file = options.root_source_file,
            .link_libc = options.link_libc,
        });

        const extension_dir = b.addInstallExtensionDir(
            resolvePath(b, root_dir, options.extension_dir, "extension") orelse @panic("root_dir or extension_dir"),
        );
        const install_lib = b.addInstallExtensionLibArtifact(lib, options.name);
        // Use the last install as the completion handle, not a public CLI step.
        extension_dir.step.dependOn(&install_lib.step);

        const install_ext = b.std_build.allocator.create(InstallExtension) catch @panic("OOM");
        install_ext.* = .{
            .lib = lib,
            .step = &extension_dir.step,
            .extension_dir = extension_dir,
        };
        return install_ext;
    }
};

pub const InitOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    debug: DebugOptions = .{},
};

pub fn create(std_build: *std.Build, options: InitOptions) *Build {
    const b = std_build.allocator.create(Build) catch @panic("OOM");
    b.* = .{
        .std_build = std_build,
        .paths = .{},
        .options = .{
            .target = options.target,
            .optimize = options.optimize,
        },
        .debug = options.debug,
        .modules = .{},
    };
    b.*.modules.builder = b;
    return b;
}

pub fn getIncludeDir(b: *Build) []const u8 {
    return b.getPath(&b.paths.include_dir, "--includedir", false);
}

pub fn getIncludeServerDir(b: *Build) []const u8 {
    return b.getPath(&b.paths.include_server_dir, "--includedir-server", false);
}

pub fn getPackageLibDir(b: *Build) []const u8 {
    return b.getPath(&b.paths.package_lib_dir, "--pkglibdir", false);
}

pub fn getLibDir(b: *Build) []const u8 {
    return b.getPath(&b.paths.lib_dir, "--libdir", false);
}
pub fn getSharedDir(b: *Build) []const u8 {
    return b.getPath(&b.paths.shared_dir, "--sharedir", true);
}

pub fn getBinDir(b: *Build) []const u8 {
    return b.getPath(&b.paths.bin_dir, "--bindir", false);
}

pub fn getExtensionDir(b: *Build) []const u8 {
    b.paths.extension_dir = b.paths.extension_dir orelse blk: {
        const shared = b.getSharedDir();
        break :blk b.std_build.pathJoin(&[_][]const u8{ shared, "extension" });
    };
    return b.paths.extension_dir.?;
}

pub fn getPGRegressPath(b: *Build) []const u8 {
    b.paths.pg_regress_path = b.paths.pg_regress_path orelse blk: {
        const pgxs = b.runPGConfig("--pgxs");
        const pgxs_src_dir = std.fs.path.dirname(std.fs.path.dirname(pgxs).?).?;
        break :blk b.std_build.pathJoin(&[_][]const u8{ pgxs_src_dir, "test/regress/pg_regress" });
    };
    return b.paths.pg_regress_path.?;
}

pub fn getPsqlPath(b: *Build) []const u8 {
    b.paths.psql_path = b.paths.psql_path orelse blk: {
        const bin_dir = b.getBinDir();
        break :blk b.std_build.pathJoin(&[_][]const u8{ bin_dir, "psql" });
    };
    return b.paths.psql_path.?;
}

const ExtensionLibOptions = struct {
    name: []const u8,
    version: ExtensionVersion,
    root_dir: ?[]const u8 = null,
    root_source_file: ?LazyPath = null,
    link_libc: bool = true,
};

pub fn addExtensionLib(b: *Build, options: ExtensionLibOptions) *Step.Compile {
    const root_dir = options.root_dir orelse
        b.std_build.pathJoin(&[_][]const u8{ "src/", options.name });

    const lib_module = b.std_build.createModule(.{
        .root_source_file = b.resolveLazyPath(root_dir, options.root_source_file, "main.zig"),
        .target = b.options.target,
        .optimize = b.options.optimize,
        .link_libc = if (options.link_libc) true else null,
    });
    lib_module.addIncludePath(.{
        .cwd_relative = b.getIncludeServerDir(),
    });

    const lib = b.std_build.addLibrary(.{
        .name = options.name,
        .linkage = .dynamic,
        .version = .{
            .major = options.version.major,
            .minor = options.version.minor,
            .patch = 0,
        },
        .root_module = lib_module,
    });
    lib.linker_allow_shlib_undefined = true;
    return lib;
}

pub fn installSharedLibExtension(b: *Build, artifact: *Step.Compile, ext_path: []const u8) void {
    b.std_build.getInstallStep().dependOn(&b.std_build.addInstallArtifact(artifact, .{
        .dest_dir = .{
            .override = .{
                .custom = b.std_build.pathJoin(&[_][]const u8{
                    b.getLibDir(),
                    ext_path,
                }),
            },
        },
    }).step);
}

pub fn addInstallExtension(b: *Build, options: InstallExtension.Options) *InstallExtension {
    return InstallExtension.create(b, options);
}

pub fn installExtension(b: *Build, options: InstallExtension.Options) *InstallExtension {
    const ext = b.addInstallExtension(options);
    b.std_build.getInstallStep().dependOn(ext.step);
    return ext;
}

pub fn installExtensionLibArtifact(b: *Build, artifact: *Step.Compile, name: []const u8) *Step.InstallFile {
    const file_artifact = b.addInstallExtensionLibArtifact(artifact, name);
    b.std_build.getInstallStep().dependOn(&file_artifact.step);
    return file_artifact;
}

pub fn addInstallExtensionLibArtifact(b: *Build, artifact: *Step.Compile, name: []const u8) *Step.InstallFile {
    const lib_suffix = artifact.rootModuleTarget().dynamicLibSuffix();
    const plugin_name = std.fmt.allocPrint(b.std_build.allocator, "{s}{s}", .{ name, lib_suffix }) catch @panic("OOM");

    const package_lib_dir = b.getPackageLibDir();
    const relative_lib_dir = b.makeRelPath(package_lib_dir);
    const check = b.splitLayoutCheck(relative_lib_dir);
    // For a split layout, let Zig's --prefix-lib-dir select the destination.
    const target_lib_dir: std.Build.InstallDir = if (check != null) .lib else .{ .custom = relative_lib_dir };

    const artifact_file = artifact.getEmittedBin();
    if (b.debug.extension_lib) {
        std.debug.print("pg_home: {s}\n", .{b.getPGHome()});
        std.debug.print("Package lib dir: {s}\n", .{package_lib_dir});

        std.debug.print("Configure step: install extension lib: {s} -> {s}/{s}\n", .{
            artifact_file.getDisplayName(),
            if (check != null) "--prefix-lib-dir" else relative_lib_dir,
            plugin_name,
        });
    }

    const install = b.std_build.addInstallFileWithDir(artifact_file, target_lib_dir, plugin_name);
    if (check) |step| install.step.dependOn(step);
    return install;
}

fn splitLayoutCheck(b: *Build, relative_lib_dir: []const u8) ?*Step {
    if (!std.mem.eql(u8, relative_lib_dir, "..") and
        !std.mem.startsWith(u8, relative_lib_dir, ".." ++ std.fs.path.sep_str)) return null;
    if (b.split_layout_check) |step| return step;

    // Zig resolves the prefix at execution time.
    const check = b.std_build.addSystemCommand(&.{
        "sh",                        "-ec",
        \\prefix=$(realpath -m -- "$1")
        \\pg_home=$(realpath -m -- "$3")
        \\if [ "$prefix" = "$pg_home" ]; then
        \\  lib_dir=$(realpath -m -- "$2")
        \\  pkg_dir=$(realpath -m -- "$4")
        \\  if [ "$lib_dir" != "$pkg_dir" ]; then
        \\    printf 'PostgreSQL uses a separate module directory. Add --prefix-lib-dir "%s" to the build command.\n' "$4" >&2
        \\    exit 1
        \\  fi
        \\fi
        ,
        "check-pgzx-install-layout",
    });
    check.addDirectoryArg2(.{ .relative = .{ .base = .deployed_prefix } }, .{ .make_absolute = true });
    check.addDirectoryArg2(.{ .relative = .{ .base = .deployed_lib } }, .{ .make_absolute = true });
    check.addArgs(&.{ b.getPGHome(), b.getPackageLibDir() });
    b.split_layout_check = &check.step;
    return &check.step;
}

pub fn addInstallExtensionDir(b: *Build, source_dir: []const u8) *Step.InstallDir {
    const source_dir_path = b.std_build.path(source_dir);
    const ext_dir = b.getExtensionDir();

    if (b.debug.extension_dir) {
        std.debug.print("Configure step: install extension dir: {s} -> {s}\n", .{ source_dir, ext_dir });
    }

    return b.std_build.addInstallDirectory(.{
        .source_dir = source_dir_path,
        .install_dir = .prefix,
        .install_subdir = ext_dir,
    });
}

pub fn installExtensionDir(b: *Build, source_dir: []const u8) void {
    b.std_build.getInstallStep().dependOn(&b.addInstallExtensionDir(source_dir).step);
}

pub const PGRegressOptions = struct {
    scripts: []const []const u8,
    root_dir: []const u8,
    /// Write results separately from SQL fixtures. Defaults to root_dir.
    output_dir: ?[]const u8 = null,

    db_user: ?[]const u8 = null,
    db_host: ?[]const u8 = null,
    db_port: ?u16 = null,
    db_name: ?[]const u8 = null,
    debug: bool = false,
    create_role: ?[]const u8 = null,
    load_extensions: ?[]const []const u8 = null,
};

pub fn addRegress(b: *Build, options: PGRegressOptions) *Step.Run {
    const pg_regress_tool = b.getPGRegressPath();
    const root_dir = options.root_dir;
    var runner = b.std_build.addSystemCommand(&[_][]const u8{
        pg_regress_tool,
        "--inputdir",
        root_dir,
        "--outputdir",
        options.output_dir orelse root_dir,
    });
    // Resolve fixture and report paths relative to the project's build.zig.
    runner.setCwd(b.std_build.path("."));

    const version = b.runPGConfig("--version");
    const first_digit = std.mem.findAny(u8, version, "0123456789") orelse @panic("pg_config returned no PostgreSQL version");
    const digits = version[first_digit..];
    const major_end = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    const major = std.fmt.parseInt(u16, digits[0..major_end], 10) catch @panic("invalid PostgreSQL version");
    if (major >= 16) runner.addArgs(&.{ "--expecteddir", root_dir });

    b.addConnectionArgs(runner, options);
    if (options.create_role) |create_role| {
        runner.addArg("--create-role");
        runner.addArg(create_role);
    }
    if (options.debug) {
        runner.addArg("--debug");
    }
    if (options.load_extensions) |list| {
        for (list) |ext| {
            runner.addArg("--load-extension");
            runner.addArg(ext);
        }
    }

    for (options.scripts) |script| {
        runner.addArg(script);
    }
    return runner;
}

pub const RunTestsOptions = struct {
    name: []const u8,

    db_user: ?[]const u8 = null,
    db_host: ?[]const u8 = null,
    db_port: ?u16 = null,
    db_name: ?[]const u8 = null,
};

/// This runs the following SQL commands:
///
///  DROP FUNCTION IF EXISTS run_tests;
///  CREATE FUNCTION run_tests() RETURNS INTEGER AS '\''$libdir/{name}'\'' LANGUAGE C IMMUTABLE;
///  SELECT run_tests();
pub fn addRunTests(b: *Build, options: RunTestsOptions) *Step.Run {
    const sql = std.fmt.allocPrint(
        b.std_build.allocator,
        \\ DROP FUNCTION IF EXISTS run_tests;
        \\ CREATE FUNCTION run_tests() RETURNS INTEGER AS '$libdir/{s}' LANGUAGE C IMMUTABLE;
        \\ SELECT run_tests();
    ,
        .{options.name},
    ) catch @panic("OOM");
    const psql_exe = b.getPsqlPath();
    const runner = b.std_build.addSystemCommand(&.{ psql_exe, "-X", "-v", "ON_ERROR_STOP=1", "-c", sql });
    b.addConnectionArgs(runner, options);
    return runner;
}

fn addConnectionArgs(b: *Build, runner: *Step.Run, options: anytype) void {
    if (options.db_host) |host| runner.addArgs(&.{ "--host", host });
    if (options.db_port) |port| runner.addArgs(&.{ "--port", b.std_build.fmt("{d}", .{port}) });
    if (options.db_user) |user| runner.addArgs(&.{ "--user", user });
    if (options.db_name) |name| runner.addArgs(&.{ "--dbname", name });
}

fn getPath(b: *Build, path: *?[]const u8, question: []const u8, relative: bool) []const u8 {
    path.* = path.* orelse blk: {
        var p = b.runPGConfig(question);
        if (relative) {
            p = b.makeRelPath(p);
        }
        break :blk p;
    };
    return path.*.?;
}

fn makeRelPath(b: *Build, path: []const u8) []const u8 {
    const cwd = b.getPGHome();
    return std.fs.path.relative(b.std_build.allocator, ".", null, cwd, path) catch @panic("failed to make relative path");
}

pub fn runPGConfig(b: *Build, question: []const u8) []const u8 {
    // The configured paths depend on the current PG_CONFIG and its output.
    b.std_build.graph.poisonCache();
    const argv = [_][]const u8{
        findPGConfig(b),
        question,
    };

    if (b.debug.pg_config) {
        std.debug.print("Running pg_config: {s} {s}\n", .{ argv[0], argv[1] });
    }

    // Build.run spawns the child and fails the build with a readable
    // message if pg_config is missing or exits non-zero.
    const path = trimWhitespace(b.std_build.run(&argv));
    if (path.len == 0) {
        @panic("pg_config failed");
    }

    if (b.debug.pg_config) {
        std.debug.print("pg_config returned: {s}\n", .{path});
    }
    return path;
}

pub fn getPGHome(b: *Build) []const u8 {
    b.paths.pg_home = b.paths.pg_home orelse blk: {
        const bindir = b.getBinDir();
        break :blk std.fs.path.dirname(bindir);
    };
    return b.paths.pg_home.?;
}

fn findPGConfig(b: *Build) []const u8 {
    return getenvOr(b, "PG_CONFIG", "pg_config");
}

fn getenvOr(b: *Build, name: []const u8, default: []const u8) []const u8 {
    return b.std_build.graph.environ_map.get(name) orelse default;
}

fn trimWhitespace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and std.ascii.isWhitespace(s[start])) : (start += 1) {}

    var end: usize = s.len;
    while (end > start and std.ascii.isWhitespace(s[end - 1])) : (end -= 1) {}

    return s[start..end];
}

fn resolveLazyPath(b: *Build, root_dir: []const u8, p: ?LazyPath, comptime default: []const u8) ?LazyPath {
    if (p) |configured_path| {
        return configured_path;
    }
    if (resolvePath(b, root_dir, null, default)) |path| {
        return .{
            .cwd_relative = path,
        };
    }
    return null;
}

fn resolvePath(b: *Build, root_dir: []const u8, p: ?[]const u8, default: []const u8) ?[]const u8 {
    if (p) |configured_path| {
        return configured_path;
    }
    return b.std_build.pathJoin(&[_][]const u8{ root_dir, default });
}
