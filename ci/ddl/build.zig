const std = @import("std");
const PgBuild = @import("pgzx").Build;

pub fn build(b: *std.Build) void {
    const name = b.option([]const u8, "name", "Extension name") orelse "demo";
    var project = PgBuild.Project.init(b, .{
        .name = name,
        .version = .{ .major = 1, .minor = 0 },
        .root_dir = "src",
        .root_source_file = "src/main.zig",
        .extension_dir = "extension",
    });
    const options = b.addOptions();
    options.addOption([]const u8, "name", name);
    options.addOption(bool, "poison", b.option(bool, "poison", "Reject analysis of backend code") orelse false);
    project.addOptions("fixture", options);
    // Deliberately create the manual install first: generation must guard both orders.
    b.getInstallStep().dependOn(&project.installExtensionDir().step);
    if (b.option(bool, "sql", "Expose the opt-in SQL step") orelse true) {
        const gen = project.installExtensionSql(b.path("src/declarations.zig"));
        b.step("sql", "Generate extension SQL").dependOn(gen);
    }
    b.getInstallStep().dependOn(&project.installExtensionLib().step);
}
