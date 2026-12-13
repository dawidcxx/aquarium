const std = @import("std");
const Io = std.Io;
const stdx = @import("stdx");

pub const AppEventBus = struct {
    pub const Spawn = struct {
        argv: []const []const u8,

        pub const Result = (std.process.SpawnError || Io.ConcurrentError || Io.QueueClosedError)!std.process.Child.Id;

        pub fn clone(self: Spawn, alloc: std.mem.Allocator) std.mem.Allocator.Error!Spawn {
            const argv = try alloc.alloc([]const u8, self.argv.len);
            for (argv, self.argv) |*arg, source| arg.* = try alloc.dupe(u8, source);
            return .{ .argv = argv };
        }
    };

    pub const MouseMove = struct {
        /// Absolute coordinates normalized to the virtual display, from 0 to 1.
        x: f64,
        y: f64,

        pub const Result = error{ OutOfMemory, InputUnavailable, InvalidCoordinates, Canceled, Closed }!void;

        pub fn clone(self: MouseMove, _: std.mem.Allocator) std.mem.Allocator.Error!MouseMove {
            return self;
        }

        pub fn valid(self: MouseMove) bool {
            return std.math.isFinite(self.x) and std.math.isFinite(self.y) and
                self.x >= 0 and self.x <= 1 and self.y >= 0 and self.y <= 1;
        }
    };

    pub const SpawnRequest = stdx.Request(Spawn, Spawn.Result);
    pub const MouseMoveRequest = stdx.Request(MouseMove, MouseMove.Result);

    /// Supported application calls. Submission methods choose the destination;
    /// only that destination receives and completes its requests.
    pub const Call = union(enum) {
        spawn_client: *SpawnRequest,
        mouse_move: *MouseMoveRequest,
    };

    pub const WaylandCommand = union(enum) {
        mouse_move: *MouseMoveRequest,
    };

    pub const ReceiveError = Io.Cancelable || Io.QueueClosedError;
    pub const SpawnError = std.process.SpawnError || Io.ConcurrentError ||
        std.mem.Allocator.Error || ReceiveError || error{InvalidArguments};

    // Destination inboxes are internal to the application bus. There is no
    // dispatcher task: each actor consumes directly from its own inbox.
    processes: stdx.EventBus(Call),
    wayland: stdx.EventBus(Call),

    pub fn init(gpa: std.mem.Allocator) AppEventBus {
        return .{
            .processes = .{ .gpa = gpa },
            .wayland = .{ .gpa = gpa },
        };
    }

    pub fn spawnClient(self: *AppEventBus, io: Io, args: Spawn) SpawnError!std.process.Child.Id {
        if (args.argv.len == 0 or args.argv[0].len == 0) return error.InvalidArguments;
        for (args.argv) |arg| {
            if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArguments;
        }
        return self.processes.call(io, .spawn_client, args);
    }

    pub fn mouseMove(self: *AppEventBus, io: Io, position: MouseMove) MouseMove.Result {
        if (!position.valid()) return error.InvalidCoordinates;
        return self.wayland.call(io, .mouse_move, position);
    }

    /// The process supervisor is the sole receiver and completes every request.
    pub fn receiveProcess(self: *AppEventBus, io: Io) ReceiveError!*SpawnRequest {
        return switch (try self.processes.receive(io)) {
            .spawn_client => |request| request,
            .mouse_move => unreachable,
        };
    }

    pub fn closeProcesses(self: *AppEventBus, io: Io) void {
        self.processes.close(io);
    }

    /// The Wayland actor is the sole receiver and completes every request.
    pub fn receiveWayland(self: *AppEventBus, io: Io) ReceiveError!WaylandCommand {
        return switch (try self.wayland.receive(io)) {
            .mouse_move => |request| .{ .mouse_move = request },
            .spawn_client => unreachable,
        };
    }

    pub fn closeWayland(self: *AppEventBus, io: Io) void {
        self.wayland.close(io);
    }
};

test "destinations receive and complete calls independently without a dispatcher" {
    const testing = std.testing;
    const io = testing.io;
    var bus = AppEventBus.init(testing.allocator);

    var spawn = try io.concurrent(AppEventBus.spawnClient, .{
        &bus, io, AppEventBus.Spawn{ .argv = &.{"example"} },
    });
    defer _ = spawn.cancel(io) catch {};
    var move = try io.concurrent(AppEventBus.mouseMove, .{
        &bus, io, AppEventBus.MouseMove{ .x = 0.25, .y = 0.75 },
    });
    defer move.cancel(io) catch {};
    const command = try bus.receiveWayland(io);
    const position = command.mouse_move.payload;
    command.mouse_move.complete(io, {});
    try move.await(io);
    try testing.expectEqual(@as(f64, 0.25), position.x);
    try testing.expectEqual(@as(f64, 0.75), position.y);

    // The mouse call finished before the process actor even received its call.
    const process_request = try bus.receiveProcess(io);
    process_request.complete(io, 123);
    try testing.expectEqual(@as(std.process.Child.Id, 123), try spawn.await(io));
}

test "closing one destination rejects its calls without closing another" {
    const testing = std.testing;
    const io = testing.io;
    var bus = AppEventBus.init(testing.allocator);
    bus.closeWayland(io);
    try testing.expectError(error.Closed, bus.mouseMove(io, .{ .x = 0, .y = 0 }));

    var spawn = try io.concurrent(AppEventBus.spawnClient, .{
        &bus, io, AppEventBus.Spawn{ .argv = &.{"example"} },
    });
    defer _ = spawn.cancel(io) catch {};
    const request = try bus.receiveProcess(io);
    request.complete(io, 123);
    try testing.expectEqual(@as(std.process.Child.Id, 123), try spawn.await(io));

    bus.closeProcesses(io);
    try testing.expectError(error.Closed, bus.spawnClient(io, .{ .argv = &.{"example"} }));
}

test "application validation applies to callers without MCP" {
    const testing = std.testing;
    const io = testing.io;
    var bus = AppEventBus.init(testing.allocator);
    // Closed inboxes ensure invalid inputs are rejected before handoff.
    bus.closeProcesses(io);
    bus.closeWayland(io);
    try testing.expectError(error.InvalidArguments, bus.spawnClient(io, .{ .argv = &.{} }));
    try testing.expectError(error.InvalidArguments, bus.spawnClient(io, .{ .argv = &.{""} }));
    try testing.expectError(error.InvalidArguments, bus.spawnClient(io, .{ .argv = &.{ "example", "a\x00b" } }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = -0.1, .y = 0 }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = 0, .y = 1.1 }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = std.math.nan(f64), .y = 0 }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = 0, .y = std.math.inf(f64) }));
}
