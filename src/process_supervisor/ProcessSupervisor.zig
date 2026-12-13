const std = @import("std");
const Io = std.Io;
const process = @import("stdx").process;
const lib = @import("lib");
const AppEventBus = lib.AppEventBus;

const log = std.log.scoped(.process_supervisor);

pub const RunError = std.mem.Allocator.Error || Io.Cancelable;

pub fn run(
    bus: *AppEventBus,
    io: Io,
    gpa: std.mem.Allocator,
    parent_env: *const std.process.Environ.Map,
    session: *lib.Session,
) RunError!void {
    defer bus.closeProcesses(io);

    // Readiness applies to every producer, not only MCP. Before this point,
    // callers remain at the unbuffered handoff and can cancel their launch.
    try session.ready.wait(io);
    try session.accessibility_ready.wait(io);

    var env = try parent_env.clone(gpa);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", session.xdg_runtime_dir);
    try env.put("WAYLAND_DISPLAY", session.wayland_display);
    _ = env.swapRemove("WAYLAND_SOCKET");
    _ = env.swapRemove("DISPLAY");
    _ = env.swapRemove("AT_SPI_BUS_ADDRESS");
    if (session.accessibility_address) |address| {
        try env.put("AT_SPI_BUS_ADDRESS", address);
        try env.put("DBUS_SESSION_BUS_ADDRESS", address);
        try env.put("GTK_A11Y", "atspi");
        try env.put("ACCESSIBILITY_ENABLED", "1");
        try env.put("QT_LINUX_ACCESSIBILITY_ALWAYS_ON", "1");
        _ = env.swapRemove("NO_AT_BRIDGE");
    }

    var children: Io.Group = .init;
    defer children.cancel(io);
    while (true) {
        const request = bus.receiveProcess(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        children.concurrent(io, runClient, .{ io, &env, request }) catch |err| request.complete(io, err);
    }
}

fn runClient(io: Io, env: *const std.process.Environ.Map, request: *AppEventBus.SpawnRequest) void {
    var child = process.spawnGroup(io, .{
        .argv = request.payload.argv,
        .environ_map = env,
        .stdout = .ignore,
    }) catch |err| {
        request.complete(io, err);
        return;
    };
    request.complete(io, child.id.?);
    _ = process.waitGroup(io, &child) catch |err| switch (err) {
        error.Canceled => return,
        else => log.err("failed to supervise client: {t}", .{err}),
    };
}
