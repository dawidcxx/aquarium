const std = @import("std");
const Io = std.Io;
const process = @import("stdx").process;
const lib = @import("lib");
const AppEventBus = lib.AppEventBus;

const Programs = lib.Programs;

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
    try discoverDisplay(io, gpa, session);
    session.display_ready.set(io);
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
        const entry = session.programs.add(io, gpa, request.payload.argv[0]) catch |err| {
            request.complete(io, err);
            continue;
        };
        const client: Client = .{ .io = io, .gpa = gpa, .programs = &session.programs, .entry = entry };
        children.concurrent(io, Client.run, .{ client, &env, session.xwayland_display, request }) catch |err| {
            session.programs.finish(io, entry, err);
            request.complete(io, err);
        };
    }
}

fn discoverDisplay(io: Io, gpa: std.mem.Allocator, session: *lib.Session) RunError!void {
    const path = try std.fmt.allocPrint(gpa, "{s}/x-display", .{session.xdg_runtime_dir});
    defer gpa.free(path);
    // The startup command can race the first Wayland connection. A River
    // build without Xwayland writes just a newline.
    for (0..100) |_| {
        const line = Io.Dir.cwd().readFile(io, path, &session.display_buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => "",
            else => return,
        };
        if (std.mem.endsWith(u8, line, "\n")) {
            if (line.len < 3 or line[0] != ':') return;
            for (line[1 .. line.len - 1]) |c| if (!std.ascii.isDigit(c)) return;
            session.xwayland_display = line[0 .. line.len - 1];
            return;
        }
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

const Client = struct {
    io: Io,
    gpa: std.mem.Allocator,
    programs: *Programs,
    entry: *Programs.Entry,

    fn spawn(self: Client, base: *const std.process.Environ.Map, display: ?[]const u8, args: AppEventBus.Spawn) AppEventBus.SpawnError!std.process.Child {
        var env = try base.clone(self.gpa);
        defer env.deinit();
        for (args.env) |v| try env.put(v.key, v.value);
        if (args.backend == .xwayland) try env.put("DISPLAY", display orelse return error.XwaylandUnavailable);
        return process.spawnGroup(self.io, .{
            .argv = args.argv,
            .cwd = if (args.cwd) |cwd| .{ .path = cwd } else .inherit,
            .environ_map = &env,
            .stdout = .pipe,
            .stderr = .pipe,
        });
    }

    fn run(self: Client, base: *const std.process.Environ.Map, display: ?[]const u8, request: *AppEventBus.SpawnRequest) void {
        const io = self.io;
        var child = self.spawn(base, display, request.payload) catch |err| {
            self.programs.finish(io, self.entry, err);
            request.complete(io, err);
            return;
        };
        // Take ownership so child.wait cannot close a pipe before its final read.
        const pipes = [_]Io.File{ child.stdout.?, child.stderr.? };
        child.stdout = null;
        child.stderr = null;
        defer for (pipes) |pipe| pipe.close(io);
        var readers: Io.Group = .init;
        for (pipes, 0..) |pipe, i| {
            readers.concurrent(io, pump, .{ self, pipe.handle, @as(Programs.Stream, @fromBackingInt(@intCast(i))) }) catch |err| {
                readers.cancel(io);
                child.kill(io);
                self.programs.finish(io, self.entry, err);
                request.complete(io, err);
                return;
            };
        }
        const pid = child.id.?;
        const id = self.programs.started(io, self.entry, pid);
        request.complete(io, .{ .pid = pid, .launch_id = id });
        const term = process.waitGroup(io, &child);
        readers.cancel(io);
        // Drain queued bytes without waiting for detached descendants to close.
        for (pipes, 0..) |pipe, i| {
            var remaining: usize = 1024 * 1024;
            while (remaining > 0) {
                const n = self.read(pipe.handle, @fromBackingInt(@intCast(i))) orelse break;
                remaining -|= n;
            }
        }
        self.programs.finish(io, self.entry, term);
    }

    fn pump(self: Client, fd: i32, stream: Programs.Stream) void {
        while (true) {
            process.waitReadable(fd) catch return;
            _ = self.read(fd, stream) orelse return;
        }
    }

    // Zio sets the parent ends of spawned pipes nonblocking.
    fn read(self: Client, fd: i32, stream: Programs.Stream) ?usize {
        const linux = std.os.linux;
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = linux.read(fd, &buf, buf.len);
            switch (linux.errno(n)) {
                .INTR => continue,
                .SUCCESS => {
                    if (n == 0) return null;
                    self.programs.append(self.io, self.gpa, self.entry, stream, buf[0..n]);
                    return n;
                },
                else => return null,
            }
        }
    }
};
