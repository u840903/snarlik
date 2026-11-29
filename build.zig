const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave debug info out of the binary");

    // The library, for `zig fetch --save` users: @import("snarlik").
    const lib = b.addModule("snarlik", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "snarlik",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "snarlik", .module = lib }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the CLI").dependOn(&run.step);

    const tests = b.step("test", "Run the tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lib })).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);
}
