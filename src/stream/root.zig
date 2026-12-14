const std = @import("std");
const Io = std.Io;
const zio = @import("zio");
const lib = @import("lib");
const capture_lib = @import("capture");
const Broadcast = @import("Broadcast.zig");
const Server = @import("Server.zig");
pub const RunError = Io.ConcurrentError || Io.net.Server.AcceptError;

pub fn listen(io: Io, address: Io.net.IpAddress) !Io.net.Server {
    if (address == .ip4) return address.listen(io, .{});
    // Keep an IPv6 wildcard from implicitly opening an IPv4 listener as well.
    const socket = try address.bind(io, .{ .mode = .stream, .protocol = .tcp, .ip6_only = true });
    errdefer socket.close(io);
    const linux = std.os.linux;
    switch (linux.errno(linux.listen(socket.handle, 128))) {
        .SUCCESS => return .{ .socket = socket, .options = {} },
        .ADDRINUSE => return error.AddressInUse,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

pub fn run(io: Io, gpa: std.mem.Allocator, listener: Io.net.Server, bus: *lib.AppEventBus, ready: *Io.Event, path: []const u8, fps: u8, origin: ?[]const u8) RunError!void {
    var broadcast: Broadcast = .{ .io = io, .gpa = gpa };
    const Event = union(enum) { producer: (Io.ConcurrentError || Io.Cancelable)!void, server: RunError!void };
    var results: [2]Event = undefined;
    var select: Io.Select(Event) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.producer, supervise, .{ &broadcast, bus, ready, path, fps });
    try select.concurrent(.server, Server.run, .{ listener, &broadcast, origin });
    return switch (try select.await()) {
        .producer => |result| result,
        .server => |result| result,
    };
}

fn supervise(broadcast: *Broadcast, bus: *lib.AppEventBus, ready: *Io.Event, path: []const u8, fps: u8) !void {
    const io = broadcast.io;
    try ready.wait(io);
    while (true) {
        const generation = try broadcast.waitForViewers();
        var producer = try io.concurrent(produce, .{ broadcast, generation, bus, path, fps });
        defer producer.cancel(io) catch {};
        try broadcast.waitForIdle(generation);
    }
}

fn produce(broadcast: *Broadcast, generation: u64, bus: *lib.AppEventBus, path: []const u8, fps: u8) Io.Cancelable!void {
    const io = broadcast.io;
    var capture: capture_lib.Capture = .{ .io = io, .path = path };
    defer capture.deinit();
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(broadcast.gpa);

    const period = Io.Duration.fromNanoseconds(std.math.divCeil(i96, std.time.ns_per_s, fps) catch unreachable);
    var backoff: i64 = 100;
    while (true) {
        try io.checkCancel();
        const started = Io.Clock.awake.now(io);
        const png = grabPng(broadcast, bus, &capture, &scratch) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                std.log.debug("desktop stream capture failed: {t}", .{err});
                capture.deinit();
                try Io.sleep(io, .fromMilliseconds(backoff), .awake);
                backoff = @min(backoff * 2, 2000);
                continue;
            },
        };
        broadcast.publish(generation, png) catch {
            try Io.sleep(io, .fromMilliseconds(backoff), .awake);
            backoff = @min(backoff * 2, 2000);
            continue;
        };
        backoff = 100;
        // A slow frame never causes a burst of catch-up captures.
        try (Io.Clock.Timestamp{ .clock = .awake, .raw = started.addDuration(period) }).wait(io);
    }
}

fn grabPng(broadcast: *Broadcast, bus: *lib.AppEventBus, capture: *capture_lib.Capture, scratch: *std.ArrayList(u8)) ![]u8 {
    const size = (try bus.outputSize(broadcast.io)) orelse return error.CaptureUnavailable;
    const crop: lib.desktop.Rect = .{ .x = 0, .y = 0, .width = size.width, .height = size.height };
    try scratch.resize(broadcast.gpa, try capture_lib.Capture.rgbLen(crop));
    try capture.grab(crop, scratch.items, true);
    // join waits for the blocking task even on cancellation, so it cannot
    // outlive the scratch buffer.
    var worker = try zio.spawnBlocking(capture_lib.Png.encode, .{ broadcast.gpa, crop, scratch.items });
    return worker.join();
}

test {
    _ = Broadcast;
    _ = Server;
}
