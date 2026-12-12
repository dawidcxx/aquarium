const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const util = b.addModule("util", .{
        .root_source_file = b.path("src/util/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const stdx = b.addModule("stdx", .{
        .root_source_file = b.path("src/stdx/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addModule("lib", .{
        .root_source_file = b.path("src/lib/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "util", .module = util },
            .{ .name = "stdx", .module = stdx },
        },
    });

    const exe = b.addExecutable(.{
        .name = "aqua",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exe/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lib", .module = lib },
                .{ .name = "stdx", .module = stdx },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run aqua");
    run_step.dependOn(&run_cmd.step);

    const util_tests = b.addTest(.{ .root_module = util });
    const lib_tests = b.addTest(.{ .root_module = lib });
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const stdx_tests = b.addTest(.{ .root_module = stdx });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(util_tests).step);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    test_step.dependOn(&b.addRunArtifact(stdx_tests).step);
}
