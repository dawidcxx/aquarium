const std = @import("std");
const Io = std.Io;
const net = @import("stdx").net;
const WaylandClient = @import("WaylandClient.zig").WaylandClient;
const lib = @import("lib");
const AppEventBus = lib.AppEventBus;

pub const RiverConnection = struct {
    pub const Command = AppEventBus.WaylandCommand;
    pub const RunError = Io.net.UnixAddress.InitError || Io.net.UnixAddress.ConnectError ||
        Io.ConcurrentError || net.WaitError || WaylandClient.Error ||
        Io.QueueClosedError || error{ ConnectFailed, WaylandSocketTimeout, WaylandHandshakeTimeout };
    const Event = union(enum) {
        readable: net.WaitError!void,
        writable: net.WaitError!void,
        command: (Io.Cancelable || Io.QueueClosedError)!Command,
    };

    bus: *AppEventBus,

    pub fn run(self: *RiverConnection, io: Io, gpa: std.mem.Allocator, path: []const u8, ready: *Io.Event) RunError!void {
        defer self.bus.closeWayland(io);
        const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
        const stream = try connect(io, path, deadline);
        defer stream.close(io);
        var client: WaylandClient = undefined;
        try client.init(gpa, stream);
        defer client.deinit();

        var buf: [3]Event = undefined;
        var select: Io.Select(Event) = .init(io, &buf);
        // A receive may already have accepted a request when another event
        // ends the actor. Complete those requests instead of discarding them.
        defer while (select.cancel()) |event| {
            switch (event) {
                .command => |result| if (result) |command| {
                    switch (command) {
                        .mouse_move => |request| request.complete(io, error.Canceled),
                    }
                } else |_| {},
                else => {},
            }
        };

        const startup: Io.Timeout = .{ .deadline = .{ .clock = .awake, .raw = deadline } };
        try select.concurrent(.readable, net.wait, .{ stream, .recv, .fromStd(startup) });
        var waiting_command = false;
        var waiting_writable = false;
        while (true) {
            if (!waiting_writable) {
                if (try client.flush()) {
                    try select.concurrent(.writable, net.wait, .{ stream, .send, .none });
                    waiting_writable = true;
                } else if (client.ready and !waiting_command) {
                    try select.concurrent(.command, AppEventBus.receiveWayland, .{ self.bus, io });
                    waiting_command = true;
                }
            }
            switch (try select.await()) {
                .readable => |result| {
                    result catch |err| switch (err) {
                        error.Timeout => return error.WaylandHandshakeTimeout,
                        else => return err,
                    };
                    const was_ready = client.ready;
                    try client.dispatch();
                    if (!was_ready and client.ready) ready.set(io);
                    if (!client.ready and Io.Clock.awake.now(io).compare(.gte, deadline))
                        return error.WaylandHandshakeTimeout;
                    try select.concurrent(.readable, net.wait, .{ stream, .recv, if (client.ready) .none else .fromStd(startup) });
                },
                .writable => |result| {
                    try result;
                    waiting_writable = false;
                },
                .command => |result| {
                    waiting_command = false;
                    switch (try result) {
                        .mouse_move => |request| request.complete(io, client.mouseMove(io, request.payload)),
                    }
                },
            }
        }
    }

    fn connect(io: Io, path: []const u8, deadline: Io.Timestamp) !Io.net.Stream {
        const address = try Io.net.UnixAddress.init(path);
        while (true) {
            return address.connect(io) catch |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => {
                    if (Io.Clock.awake.now(io).compare(.gte, deadline)) return error.WaylandSocketTimeout;
                    try Io.sleep(io, .fromMilliseconds(20), .awake);
                    continue;
                },
                else => return err,
            };
        }
    }
};
