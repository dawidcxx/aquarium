const std = @import("std");
const Io = std.Io;
const net = @import("stdx").net;
const WaylandClient = @import("WaylandClient.zig").WaylandClient;
const Callback = @import("wayland").client.wl.Callback;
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
    client: WaylandClient = undefined,

    pub fn run(self: *RiverConnection, io: Io, gpa: std.mem.Allocator, path: []const u8, ready: *Io.Event) RunError!void {
        defer self.bus.closeWayland(io);
        const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
        const stream = try connect(io, path, deadline);
        defer stream.close(io);
        const client = &self.client;
        try client.init(io, gpa, stream, self.bus);
        defer client.deinit();
        try self.setup(io, stream, deadline);
        ready.set(io);

        var buf: [3]Event = undefined;
        var select: Io.Select(Event) = .init(io, &buf);
        // A receive may already have accepted a request when another event
        // ends the actor. Complete those requests instead of discarding them.
        defer while (select.cancel()) |event| {
            switch (event) {
                .command => |result| if (result) |command| {
                    command.cancel(io);
                } else |_| {},
                else => {},
            }
        };

        try select.concurrent(.readable, net.wait, .{ stream, .recv, .none });
        var waiting_command = false;
        var waiting_writable = false;
        while (true) {
            if (!waiting_writable) {
                if (try client.flush()) {
                    try select.concurrent(.writable, net.wait, .{ stream, .send, .none });
                    waiting_writable = true;
                } else if (!waiting_command) {
                    try select.concurrent(.command, AppEventBus.receiveWayland, .{ self.bus, io });
                    waiting_command = true;
                }
            }
            switch (try select.await()) {
                .readable => |result| {
                    try result;
                    try client.dispatch();
                    try select.concurrent(.readable, net.wait, .{ stream, .recv, .none });
                },
                .writable => |result| {
                    try result;
                    waiting_writable = false;
                },
                .command => |result| {
                    waiting_command = false;
                    switch (try result) {
                        .mouse_move => |request| request.complete(io, client.mouseMove(io, request.payload)),
                        .windows => |request| request.complete(io, client.windows.snapshot()),
                        .clipboard_read => |request| client.clipboard.read(client.display, request),
                        .output_size => |request| request.complete(io, client.windows.size),
                        .window_action => |request| client.windows.enqueue(client.manager.?, request),
                        .input => |request| request.complete(io, client.input(io, request.payload)),
                    }
                },
            }
        }
    }

    fn setup(self: *RiverConnection, io: Io, stream: Io.net.Stream, deadline: Io.Timestamp) RunError!void {
        while (!self.client.managed) try self.dispatchStartup(io, stream, deadline);
        try self.client.setupInput(io);

        // Clients launched after readiness must see the seat capabilities
        // from the start. Keep dispatching River events until it has applied them.
        const sync = try self.client.display.sync();
        defer sync.destroy();
        var done = false;
        sync.setListener(*bool, onSync, &done);
        while (!done) try self.dispatchStartup(io, stream, deadline);
    }

    fn onSync(_: *Callback, _: Callback.Event, done: *bool) void {
        done.* = true;
    }

    fn dispatchStartup(self: *RiverConnection, io: Io, stream: Io.net.Stream, deadline: Io.Timestamp) RunError!void {
        const timeout: Io.Timeout = .{ .deadline = .{ .clock = .awake, .raw = deadline } };
        while (true) {
            if (Io.Clock.awake.now(io).compare(.gte, deadline)) return error.WaylandHandshakeTimeout;
            const blocked = try self.client.flush();
            net.wait(stream, if (blocked) .send else .recv, .fromStd(timeout)) catch |err| switch (err) {
                error.Timeout => return error.WaylandHandshakeTimeout,
                else => return err,
            };
            if (!blocked) return self.client.dispatch();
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
