//! A private AT-SPI registry for clients of this Aquarium session.
const std = @import("std");
const Io = std.Io;
const zio = @import("zio");
const lib = @import("lib");
const process = @import("stdx").process;
const AtSpi = @import("AtSpi.zig");
const Bus = lib.AppEventBus;
pub const RunError = Io.Cancelable || std.mem.Allocator.Error;

pub fn run(bus: *Bus, io: Io, gpa: std.mem.Allocator, parent: *const std.process.Environ.Map, session: *lib.Session, address: [:0]const u8) RunError!void {
    defer bus.closeAccess(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var services: Io.Group = .init;
    defer services.cancel(io);
    const available = setup(&services, io, arena.allocator(), parent, session, address) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => blk: {
            std.log.warn("accessibility unavailable: {t}", .{err});
            services.cancel(io);
            break :blk false;
        },
    };
    if (available) session.accessibility_address = address;
    session.accessibility_ready.set(io);
    while (true) {
        const request = bus.receiveAccess(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        if (!available) {
            request.complete(io, error.AccessibilityUnavailable);
            continue;
        }
        var worker = zio.spawnBlocking(AtSpi.execute, .{ address, request.payload }) catch {
            request.complete(io, error.AccessibilityUnavailable);
            continue;
        };
        request.complete(io, worker.join());
    }
}

fn setup(services: *Io.Group, io: Io, alloc: std.mem.Allocator, parent: *const std.process.Environ.Map, session: *lib.Session, address: [:0]const u8) !bool {
    const registry = parent.get("AQUARIUM_AT_SPI_REGISTRY") orelse findRegistry(io) orelse return error.RegistryNotFound;
    const env = try alloc.create(std.process.Environ.Map);
    env.* = try parent.clone(alloc);
    try env.put("XDG_RUNTIME_DIR", session.xdg_runtime_dir);
    try env.put("DBUS_SESSION_BUS_ADDRESS", address);
    try env.put("AT_SPI_BUS_ADDRESS", address);
    _ = env.swapRemove("DISPLAY");
    _ = env.swapRemove("WAYLAND_SOCKET");
    try env.put("WAYLAND_DISPLAY", session.wayland_display);
    // No service directories: don't activate host portals or desktop services.
    const config = try std.fmt.allocPrint(alloc, "{s}/accessibility.conf", .{session.xdg_runtime_dir});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data =
        \\<busconfig>
        \\  <type>accessibility</type>
        \\  <listen>unix:tmpdir=/tmp</listen>
        \\  <auth>EXTERNAL</auth>
        \\  <policy context="default">
        \\    <allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/>
        \\  </policy>
        \\</busconfig>
    });
    const args = try alloc.dupe([]const u8, &.{
        "dbus-daemon",
        "--nofork",
        try std.fmt.allocPrint(alloc, "--config-file={s}", .{config}),
        try std.fmt.allocPrint(alloc, "--address={s}", .{address}),
    });
    try services.concurrent(io, supervise, .{ io, env, args });
    const socket = try std.fmt.allocPrint(alloc, "{s}/atspi", .{session.xdg_runtime_dir});
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(2));
    while (true) {
        Io.Dir.accessAbsolute(io, socket, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (Io.Clock.awake.now(io).compare(.gte, deadline)) return error.BusStartupTimeout;
                try Io.sleep(io, .fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        break;
    }
    try services.concurrent(io, supervise, .{ io, env, try alloc.dupe([]const u8, &.{registry}) });
    while (Io.Clock.awake.now(io).compare(.lt, deadline)) {
        var worker = try zio.spawnBlocking(AtSpi.ready, .{address});
        if (worker.join()) return true;
        try Io.sleep(io, .fromMilliseconds(15), .awake);
    }
    return error.RegistryStartupTimeout;
}

fn findRegistry(io: Io) ?[]const u8 {
    for ([_][]const u8{ "/usr/libexec/at-spi2-registryd", "/usr/lib/at-spi2-core/at-spi2-registryd", "/usr/lib/at-spi2-registryd" }) |path| {
        Io.Dir.accessAbsolute(io, path, .{}) catch continue;
        return path;
    }
    return null;
}

fn supervise(io: Io, env: *const std.process.Environ.Map, argv: []const []const u8) void {
    _ = process.runSupervised(io, .{ .argv = argv, .environ_map = env, .stdout = .ignore }) catch |err| {
        if (err != error.Canceled) std.log.warn("{s}: {t}", .{ argv[0], err });
    };
}
