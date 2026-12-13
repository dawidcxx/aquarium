const std = @import("std");
const Io = std.Io;
const stdx = @import("stdx");
const desktop = @import("Desktop.zig");

pub const AppEventBus = struct {
    pub const Spawn = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        env: []const Variable = &.{},
        backend: Backend = .wayland,

        pub const Backend = enum { wayland, xwayland };
        pub const Variable = struct { key: []const u8, value: []const u8 };
        pub const Started = struct { pid: std.process.Child.Id, launch_id: usize };
        pub const Result = SpawnError!Started;

        pub fn clone(self: Spawn, alloc: std.mem.Allocator) std.mem.Allocator.Error!Spawn {
            const argv = try alloc.alloc([]const u8, self.argv.len);
            for (argv, self.argv) |*arg, source| arg.* = try alloc.dupe(u8, source);
            const env = try alloc.alloc(Variable, self.env.len);
            for (env, self.env) |*dest, src| dest.* = .{
                .key = try alloc.dupe(u8, src.key),
                .value = try alloc.dupe(u8, src.value),
            };
            return .{
                .argv = argv,
                .cwd = if (self.cwd) |cwd| try alloc.dupe(u8, cwd) else null,
                .env = env,
                .backend = self.backend,
            };
        }
    };

    pub const MouseMove = desktop.Point;
    const Empty = struct {
        pub fn clone(self: Empty, _: std.mem.Allocator) std.mem.Allocator.Error!Empty {
            return self;
        }
    };

    pub const SpawnRequest = stdx.Request(Spawn, Spawn.Result);
    pub const ActionError = error{ Canceled, Closed, OutOfMemory, WindowNotFound, InputUnavailable, TooManyRequests };
    pub const ActionRequest = stdx.Request(desktop.WindowAction, ActionError!void);
    pub const WindowResult = (std.mem.Allocator.Error || ReceiveError)!desktop.Owned(desktop.Windows);
    pub const ObservationResult = error{
        Canceled,
        Closed,
        OutOfMemory,
        InvalidArguments,
        CaptureUnavailable,
        ScreenshotFailed,
        OcrUnavailable,
        VisionUnavailable,
        InferenceFailed,
    }!desktop.Owned(desktop.Frame);
    pub const ObservationRequest = stdx.Request(desktop.Observation, ObservationResult);
    pub const ClipboardResult = error{ Canceled, Closed, OutOfMemory, ClipboardUnavailable, ClipboardEmpty, ClipboardNotText, ClipboardTooLarge, ClipboardTransferFailed }!desktop.Owned([]const u8);
    pub const ClipboardRequest = stdx.Request(Empty, ClipboardResult);
    pub const AccessError = error{ Canceled, Closed, OutOfMemory, InvalidArguments, AccessibilityUnavailable, NodeNotFound, ActionUnavailable, ActionFailed, AccessibilityTimeout };
    pub const AccessResult = AccessError!desktop.Owned(desktop.Tree);
    pub const AccessRequest = stdx.Request(desktop.Access, AccessResult);
    const AccessCommand = union(enum) { access: *AccessRequest };

    pub const WaylandCommand = union(enum) {
        mouse_move: *stdx.Request(MouseMove, MouseMove.Result),
        windows: *stdx.Request(Empty, WindowResult),
        output_size: *stdx.Request(Empty, ?desktop.Size),
        window_action: *ActionRequest,
        clipboard_read: *ClipboardRequest,
        input: *stdx.Request(desktop.Input, desktop.InputError!void),

        pub fn cancel(self: WaylandCommand, io: Io) void {
            switch (self) {
                .output_size => |request| request.complete(io, null),
                inline else => |request| request.complete(io, error.Canceled),
            }
        }
    };
    const VisionCommand = union(enum) { observe: *ObservationRequest };
    const ProcessCommand = union(enum) { spawn_client: *SpawnRequest };

    pub const ReceiveError = Io.Cancelable || Io.QueueClosedError;
    pub const SpawnError = std.process.SpawnError || Io.ConcurrentError ||
        std.mem.Allocator.Error || ReceiveError || error{ InvalidArguments, XwaylandUnavailable };

    // Destination inboxes are internal to the application bus. There is no
    // dispatcher task: each actor consumes directly from its own inbox.
    processes: stdx.EventBus(ProcessCommand),
    wayland: stdx.EventBus(WaylandCommand),
    vision: stdx.EventBus(VisionCommand),
    accessibility: stdx.EventBus(AccessCommand),
    window_revision: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: std.mem.Allocator) AppEventBus {
        return .{
            .processes = .{ .gpa = gpa },
            .wayland = .{ .gpa = gpa },
            .vision = .{ .gpa = gpa },
            .accessibility = .{ .gpa = gpa },
        };
    }

    pub fn spawnClient(self: *AppEventBus, io: Io, args: Spawn) SpawnError!Spawn.Started {
        if (args.argv.len == 0 or args.argv[0].len == 0) return error.InvalidArguments;
        for (args.argv) |arg| {
            if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArguments;
        }
        if (args.cwd) |cwd| {
            if (!std.fs.path.isAbsolute(cwd) or std.mem.indexOfScalar(u8, cwd, 0) != null) return error.InvalidArguments;
        }
        for (args.env) |v| {
            if (v.key.len == 0 or std.mem.indexOfAny(u8, v.key, "=\x00") != null or
                std.mem.indexOfScalar(u8, v.value, 0) != null) return error.InvalidArguments;
            for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "AT_SPI_BUS_ADDRESS" }) |reserved| {
                if (std.mem.eql(u8, reserved, v.key)) return error.InvalidArguments;
            }
        }
        return self.processes.call(io, .spawn_client, args);
    }

    pub fn mouseMove(self: *AppEventBus, io: Io, position: MouseMove) MouseMove.Result {
        if (!position.valid()) return error.InvalidCoordinates;
        return self.wayland.call(io, .mouse_move, position);
    }

    /// The process supervisor is the sole receiver and completes every request.
    pub fn receiveProcess(self: *AppEventBus, io: Io) ReceiveError!*SpawnRequest {
        return (try self.processes.receive(io)).spawn_client;
    }

    pub fn closeProcesses(self: *AppEventBus, io: Io) void {
        self.processes.close(io);
    }

    /// The Wayland actor is the sole receiver and completes every request.
    pub fn receiveWayland(self: *AppEventBus, io: Io) ReceiveError!WaylandCommand {
        return self.wayland.receive(io);
    }

    pub fn closeWayland(self: *AppEventBus, io: Io) void {
        self.wayland.close(io);
    }

    pub fn listWindows(self: *AppEventBus, io: Io) WindowResult {
        return self.wayland.call(io, .windows, .{});
    }

    pub fn clipboardRead(self: *AppEventBus, io: Io) ClipboardResult {
        return self.wayland.call(io, .clipboard_read, .{});
    }

    pub fn outputSize(self: *AppEventBus, io: Io) (std.mem.Allocator.Error || ReceiveError)!?desktop.Size {
        return self.wayland.call(io, .output_size, .{});
    }

    pub fn windowAction(self: *AppEventBus, io: Io, id: []const u8, kind: @FieldType(desktop.WindowAction, "kind")) ActionError!void {
        return self.wayland.call(io, .window_action, .{ .id = desktop.windowId(id) orelse return error.WindowNotFound, .kind = kind });
    }

    pub fn input(self: *AppEventBus, io: Io, command: desktop.Input) desktop.InputError!void {
        if (!command.valid()) return error.InvalidArguments;
        return self.wayland.call(io, .input, command);
    }

    pub fn windowRevision(self: *AppEventBus) u32 {
        return self.window_revision.load(.acquire);
    }

    pub fn windowsChanged(self: *AppEventBus, io: Io) void {
        _ = self.window_revision.fetchAdd(1, .release);
        io.futexWake(u32, &self.window_revision.raw, std.math.maxInt(u32));
    }

    pub fn waitForWindowChange(self: *AppEventBus, io: Io, revision: u32, timeout: Io.Timeout) Io.Cancelable!void {
        try io.futexWaitTimeout(u32, &self.window_revision.raw, revision, timeout);
    }

    pub fn observe(self: *AppEventBus, io: Io, observation: desktop.Observation) ObservationResult {
        if (observation.region) |region| {
            if (region.width == 0 or region.height == 0) return error.InvalidArguments;
        }
        return self.vision.call(io, .observe, observation);
    }

    pub fn receiveObservation(self: *AppEventBus, io: Io) ReceiveError!*ObservationRequest {
        return (try self.vision.receive(io)).observe;
    }

    pub fn closeVision(self: *AppEventBus, io: Io) void {
        self.vision.close(io);
    }

    pub fn access(self: *AppEventBus, io: Io, command: desktop.Access) AccessResult {
        switch (command) {
            .tree => |t| if (t.max_nodes == 0 or t.max_nodes > 1024 or (t.root != null and t.root.?.len == 0)) return error.InvalidArguments,
            .action => |a| if (a.id.len == 0 or a.action.len == 0) return error.InvalidArguments,
        }
        return self.accessibility.call(io, .access, command);
    }

    pub fn receiveAccess(self: *AppEventBus, io: Io) ReceiveError!*AccessRequest {
        return (try self.accessibility.receive(io)).access;
    }

    pub fn closeAccess(self: *AppEventBus, io: Io) void {
        self.accessibility.close(io);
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
    process_request.complete(io, .{ .pid = 123, .launch_id = 1 });
    try testing.expectEqual(@as(std.process.Child.Id, 123), (try spawn.await(io)).pid);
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
    request.complete(io, .{ .pid = 123, .launch_id = 1 });
    try testing.expectEqual(@as(std.process.Child.Id, 123), (try spawn.await(io)).pid);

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
    try testing.expectError(error.InvalidArguments, bus.spawnClient(io, .{ .argv = &.{"example"}, .cwd = "relative" }));
    for ([_][]const u8{ "", "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "WAYLAND_SOCKET", "DBUS_SESSION_BUS_ADDRESS", "AT_SPI_BUS_ADDRESS", "key=value", "bad\x00key" }) |key| {
        try testing.expectError(error.InvalidArguments, bus.spawnClient(io, .{
            .argv = &.{"example"},
            .env = &.{.{ .key = key, .value = "test" }},
        }));
    }
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = -0.1, .y = 0 }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = 0, .y = 1.1 }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = std.math.nan(f64), .y = 0 }));
    try testing.expectError(error.InvalidCoordinates, bus.mouseMove(io, .{ .x = 0, .y = std.math.inf(f64) }));
}
