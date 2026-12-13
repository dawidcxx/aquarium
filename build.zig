const std = @import("std");
const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zio = b.dependency("zio", .{ .target = target, .optimize = optimize }).module("zio");

    const util = b.addModule("util", .{
        .root_source_file = b.path("src/util/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const stdx = b.addModule("stdx", .{
        .root_source_file = b.path("src/stdx/root.zig"),
        .imports = &.{.{ .name = "zio", .module = zio }},
        .target = target,
        .optimize = optimize,
    });

    const scanner = Scanner.create(b, .{});
    scanner.addCustomProtocol(b.path("protocol/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-virtual-pointer-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/virtual-keyboard-unstable-v1.xml"));
    scanner.generate("river_window_manager_v1", 7);
    scanner.generate("zwlr_virtual_pointer_manager_v1", 2);
    scanner.generate("zwp_virtual_keyboard_manager_v1", 1);
    scanner.generate("wl_seat", 9);
    scanner.generate("wl_output", 4);
    const wayland = b.createModule(.{
        .root_source_file = scanner.result,
        .target = target,
        .optimize = optimize,
    });
    wayland.linkSystemLibrary("wayland-client", .{});

    const mcp = b.addModule("mcp", .{
        .root_source_file = b.path("src/mcp/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const river = b.addModule("river", .{
        .root_source_file = b.path("src/river/RiverConnection.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "stdx", .module = stdx },
            .{ .name = "wayland", .module = wayland },
        },
    });

    const lib = b.addModule("lib", .{
        .root_source_file = b.path("src/lib/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "util", .module = util },
            .{ .name = "stdx", .module = stdx },
            .{ .name = "river", .module = river },
            .{ .name = "mcp", .module = mcp },
        },
    });

    const exe = b.addExecutable(.{
        .name = "aquarium",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exe/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lib", .module = lib },
                .{ .name = "zio", .module = zio },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run aquarium");
    run_step.dependOn(&run_cmd.step);

    const util_tests = b.addTest(.{ .root_module = util });
    const lib_tests = b.addTest(.{ .root_module = lib });
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const stdx_tests = b.addTest(.{ .root_module = stdx });
    const mcp_tests = b.addRunArtifact(b.addTest(.{ .root_module = mcp }));
    b.step("test-mcp", "Run standalone MCP tests").dependOn(&mcp_tests.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&mcp_tests.step);
    test_step.dependOn(&b.addRunArtifact(util_tests).step);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    test_step.dependOn(&b.addRunArtifact(stdx_tests).step);
}
