const std = @import("std");
const zio = @import("zio");
const lib = @import("lib");
const desktop = lib.desktop;
const Bus = lib.AppEventBus;
const Model = @import("Model.zig").Model;
const Io = std.Io;
const log = std.log.scoped(.vision);

pub const RunError = std.mem.Allocator.Error || Io.Cancelable;

pub fn run(
    bus: *Bus,
    io: Io,
    gpa: std.mem.Allocator,
    parent_env: *const std.process.Environ.Map,
    session: *const lib.Session,
) RunError!void {
    defer bus.closeVision(io);
    var env = try parent_env.clone(gpa);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", session.xdg_runtime_dir);
    try env.put("WAYLAND_DISPLAY", session.wayland_display);
    _ = env.swapRemove("WAYLAND_SOCKET");
    _ = env.swapRemove("DISPLAY");

    var model: Model = .{};
    defer model.deinit(std.heap.smp_allocator);
    while (true) {
        const request = bus.receiveObservation(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        request.complete(io, observe(bus, io, gpa, &env, &model, request.payload));
    }
}

fn observe(
    bus: *Bus,
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    model: *Model,
    observation: desktop.Observation,
) Bus.ObservationResult {
    const size = (try bus.outputSize(io)) orelse return error.CaptureUnavailable;
    const crop = observation.region orelse desktop.Rect{ .x = 0, .y = 0, .width = size.width, .height = size.height };
    if (!crop.fits(size.width, size.height)) return error.InvalidArguments;

    // grim uses its own capture-only Wayland connection. It encodes the PNG
    // outside the executor, and never needs the window-management connection.
    var geometry_buf: [64]u8 = undefined;
    const geometry = std.fmt.bufPrint(&geometry_buf, "{d},{d} {d}x{d}", .{
        crop.x, crop.y, crop.width, crop.height,
    }) catch unreachable;
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "grim", "-s", "1", "-g", geometry, "-" },
        .environ_map = env,
        .stdout_limit = .limited(32 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .deadline = .{ .clock = .awake, .raw = Io.Clock.awake.now(io).addDuration(.fromSeconds(5)) } },
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return error.CaptureUnavailable,
        else => return error.ScreenshotFailed,
    };
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);
    if (!result.term.success()) {
        log.warn("grim failed: {s}", .{result.stderr});
        return error.ScreenshotFailed;
    }
    if (!isPngOfSize(result.stdout, crop)) return error.ScreenshotFailed;

    if (observation.kind != .screenshot) {
        // Only one worker at a time may access the loaded ncnn nets. Joining
        // also keeps the PNG and model alive through supervisor cancellation.
        var worker = zio.spawnBlocking(Model.run, .{ model, result.stdout, size, crop, observation.kind == .describe }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return error.InferenceFailed;
        };
        return worker.join();
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const png = try arena.allocator().dupe(u8, result.stdout);
    return .{ .arena = arena, .value = .{ .width = size.width, .height = size.height, .region = crop, .png = png } };
}

fn isPngOfSize(bytes: []const u8, crop: desktop.Rect) bool {
    return bytes.len >= 24 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") and
        std.mem.eql(u8, bytes[12..16], "IHDR") and
        std.mem.readInt(u32, bytes[16..20], .big) == crop.width and
        std.mem.readInt(u32, bytes[20..24], .big) == crop.height;
}
