const std = @import("std");
const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zio = b.dependency("zio", .{ .target = target, .optimize = optimize }).module("zio");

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
    scanner.addCustomProtocol(b.path("protocol/ext-data-control-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-screencopy-unstable-v1.xml"));
    scanner.generate("ext_data_control_manager_v1", 1);
    scanner.generate("zwlr_screencopy_manager_v1", 3);
    scanner.generate("wl_shm", 1);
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

    const stdx_mcp = b.addModule("stdx_mcp", .{
        .root_source_file = b.path("src/stdx/mcp/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addModule("lib", .{
        .root_source_file = b.path("src/lib/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "stdx", .module = stdx }},
    });

    const xkb = b.addTranslateC(.{
        .root_source_file = b.path("src/river/xkbcommon_c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    xkb.linkSystemLibrary("xkbcommon", .{});

    const river = b.addModule("river", .{
        .root_source_file = b.path("src/river/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lib", .module = lib },
            .{ .name = "stdx", .module = stdx },
            .{ .name = "wayland", .module = wayland },
            .{ .name = "xkbcommon", .module = xkb.createModule() },
            .{ .name = "zio", .module = zio },
        },
    });
    river.linkSystemLibrary("xkbcommon", .{});

    const capture = b.addModule("capture", .{
        .root_source_file = b.path("src/capture/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lib", .module = lib },
            .{ .name = "stdx", .module = stdx },
            .{ .name = "wayland", .module = wayland },
        },
    });

    const ncnn = b.addTranslateC(.{
        .root_source_file = b.path("src/vision/ncnn_c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ncnn.linkSystemLibrary("ncnn", .{});
    const vision = b.addModule("vision", .{
        .root_source_file = b.path("src/vision/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lib", .module = lib },
            .{ .name = "zio", .module = zio },
            .{ .name = "ncnn_c", .module = ncnn.createModule() },
            .{ .name = "capture", .module = capture },
        },
    });
    vision.linkSystemLibrary("ncnn", .{});

    const stream = b.addModule("stream", .{
        .root_source_file = b.path("src/stream/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "capture", .module = capture },
            .{ .name = "lib", .module = lib },
            .{ .name = "zio", .module = zio },
        },
    });

    const sd_bus = b.addTranslateC(.{
        .root_source_file = b.path("src/accessibility/sd_bus.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sd_bus.linkSystemLibrary("libsystemd", .{ .use_pkg_config = .force });
    const accessibility = b.addModule("accessibility", .{
        .root_source_file = b.path("src/accessibility/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lib", .module = lib },
            .{ .name = "stdx", .module = stdx },
            .{ .name = "zio", .module = zio },
            .{ .name = "sd_bus", .module = sd_bus.createModule() },
        },
    });
    accessibility.linkSystemLibrary("libsystemd", .{ .use_pkg_config = .force });

    const mcp = b.addModule("mcp", .{
        .root_source_file = b.path("src/mcp/McpServer.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lib", .module = lib },
            .{ .name = "stdx_mcp", .module = stdx_mcp },
        },
    });

    const process_supervisor = b.addModule("process_supervisor", .{
        .root_source_file = b.path("src/process_supervisor/ProcessSupervisor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lib", .module = lib },
            .{ .name = "stdx", .module = stdx },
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
                .{ .name = "river", .module = river },
                .{ .name = "mcp", .module = mcp },
                .{ .name = "process_supervisor", .module = process_supervisor },
                .{ .name = "vision", .module = vision },
                .{ .name = "stream", .module = stream },
                .{ .name = "accessibility", .module = accessibility },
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

    const lib_tests = b.addTest(.{ .root_module = lib });
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const stdx_tests = b.addTest(.{ .root_module = stdx });
    const mcp_tests = b.addRunArtifact(b.addTest(.{ .root_module = stdx_mcp }));
    b.step("test-mcp", "Run standalone MCP tests").dependOn(&mcp_tests.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&mcp_tests.step);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    test_step.dependOn(&b.addRunArtifact(stdx_tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = stream })).step);
}
