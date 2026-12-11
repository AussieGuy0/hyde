const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zliquid = b.dependency("zliquid", .{ .target = target, .optimize = optimize });
    const zmark = b.dependency("zmark", .{ .target = target, .optimize = optimize });

    // The core: reading, rendering and writing a site.
    const hyde = b.addModule("hyde", .{
        .root_source_file = b.path("src/hyde.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zliquid", .module = zliquid.module("zliquid") },
            .{ .name = "zmark", .module = zmark.module("zmark") },
        },
    });

    // Plugins, built on the core's API.
    const plugins = b.addModule("plugins", .{
        .root_source_file = b.path("plugins/plugins.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "hyde", .module = hyde }},
    });

    const exe = b.addExecutable(.{
        .name = "hyde",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "hyde", .module = hyde },
                .{ .name = "plugins", .module = plugins },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run hyde");
    run_step.dependOn(&run_cmd.step);

    // A tool printing the highlighter's HTML for a file, to compare with
    // Rouge's: zig build highlight-tool && zig-out/bin/hyde-highlight java A.java
    const hl = b.addExecutable(.{
        .name = "hyde-highlight",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/highlight.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "plugins", .module = plugins }},
        }),
    });
    const hl_step = b.step("highlight-tool", "Build the highlighter tool");
    hl_step.dependOn(&b.addInstallArtifact(hl, .{}).step);

    const test_step = b.step("test", "Run the unit tests and the fixture test");
    for ([_]*std.Build.Module{ hyde, plugins, exe.root_module }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // The end-to-end test: test/fixture/site must build into exactly the
    // files in test/fixture/expected. `zig build update-fixture` rewrites
    // them after an intended change.
    const fixture = b.addExecutable(.{
        .name = "hyde-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fixture.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "hyde", .module = hyde },
                .{ .name = "plugins", .module = plugins },
            },
        }),
    });
    const fixture_test = b.addRunArtifact(fixture);
    fixture_test.addDirectoryArg(b.path("test/fixture/site"));
    fixture_test.addDirectoryArg(b.path("test/fixture/expected"));
    _ = fixture_test.addOutputDirectoryArg("site");
    fixture_test.has_side_effects = true;
    test_step.dependOn(&fixture_test.step);

    const fixture_update = b.addRunArtifact(fixture);
    fixture_update.addDirectoryArg(b.path("test/fixture/site"));
    fixture_update.addDirectoryArg(b.path("test/fixture/expected"));
    fixture_update.has_side_effects = true;
    b.step("update-fixture", "Rewrite test/fixture/expected from hyde's build").dependOn(&fixture_update.step);
}
