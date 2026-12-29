const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zui = b.dependency("zui", .{ .target = target, .optimize = optimize });

    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);

    const exe = b.addExecutable(.{
        .name = "agent-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui.module("zui") },
                .{ .name = "build_options", .module = options.createModule() },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run agent-tui");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // The sandbox starts this program again, so it is tested from outside.
    const paths = b.addOptions();
    paths.addOptionPath("program", exe.getEmittedBin());
    const sandbox_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/sandbox_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "paths", .module = paths.createModule() }},
    }) });
    test_step.dependOn(&b.addRunArtifact(sandbox_tests).step);
}
