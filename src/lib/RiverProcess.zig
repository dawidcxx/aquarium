const std = @import("std");

const assert = std.debug.assert;

const ProgramOptions = @import("./ProgramOptions.zig").ProgramOptions;

const log = std.log.scoped(.aquarium_river_process);

pub const RiverProcess = struct {
    env: std.process.Environ.Map,
    river_path: []const u8,

    child: std.process.Child,
    pid: std.posix.pid_t,
    state: std.atomic.Value(State) = .init(.unspawned),

    inbox_buf: [16]Message,
    inbox: std.Io.Queue(Message),

    const Self = @This();

    const State = enum(u8) { unspawned, spawned, polling, exited };

    pub const Message = union(enum) {
        kill: struct {
            signal: *std.Io.Semaphore,
        },
    };

    pub fn initHeadless(
        self: *Self,
        gpa: std.mem.Allocator,
        parent_env: *const std.process.Environ.Map,
        program_options: ProgramOptions,
    ) !void {
        var env = try parent_env.clone(gpa);
        errdefer env.deinit();

        try env.put("XDG_RUNTIME_DIR", program_options.xdg_runtime_dir.path);
        try env.put("WLR_BACKENDS", "headless");
        try env.put("WLR_HEADLESS_OUTPUTS", "1");
        try env.put("WLR_RENDERER", "gles2");
        try env.put("WLR_RENDERER_ALLOW_SOFTWARE", "1");
        try env.put("WLR_LIBINPUT_NO_DEVICES", "1");
        _ = env.swapRemove("WAYLAND_DISPLAY");
        _ = env.swapRemove("DISPLAY");

        const config_path = try program_options.xdg_runtime_dir.configPath(gpa);
        defer gpa.free(config_path);
        try env.put("XDG_CONFIG_HOME", config_path);

        self.* = .{
            .env = env,
            .river_path = program_options.river_path,
            .child = undefined,
            .pid = undefined,
            .inbox_buf = undefined,
            .inbox = undefined,
        };
        self.inbox = .init(&self.inbox_buf);
    }

    pub fn deinit(self: *Self) void {
        self.env.deinit();
    }

    pub fn kill(self: *Self, io: std.Io) void {
        assert(self.state.load(.acquire) == .polling);

        var signal: std.Io.Semaphore = .{};
        self.inbox.putOneUncancelable(io, .{ .kill = .{ .signal = &signal } }) catch return;
        signal.waitUncancelable(io);
    }

    pub fn spawn(self: *Self, io: std.Io) !void {
        assert(self.state.load(.acquire) == .unspawned);

        self.child = try std.process.spawn(io, .{
            .argv = &.{self.river_path},
            .environ_map = &self.env,
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
            .pgid = 0,
        });
        self.pid = self.child.id orelse return error.SpawnFailed;
        self.state.store(.spawned, .release);
    }

    pub fn poll(self: *Self, io: std.Io) std.Io.Cancelable!void {
        assert(self.state.load(.acquire) == .spawned);
        self.state.store(.polling, .release);

        defer self.child.kill(io);

        var select_buf: [8]Select = undefined;
        var select: std.Io.Select(Select) = .init(io, &select_buf);
        defer drainInbox(&self.inbox, io);
        defer drainSelect(&select, io);
        defer self.inbox.close(io);

        select.concurrent(.exited, Select.waitChild, .{ io, &self.child }) catch unreachable;
        select.concurrent(.message, Select.getInboxMsg, .{ io, &self.inbox }) catch unreachable;

        log.info("Running river (pid={})", .{self.pid});

        while (true) {
            switch (try select.await()) {
                .exited => |maybe_term| {
                    const term = maybe_term catch |e| switch (e) {
                        error.Canceled => return error.Canceled,
                        else => {
                            log.err("failed to wait on river: {}", .{e});
                            return;
                        },
                    };
                    log.info("river exited ({t})", .{std.meta.activeTag(term)});
                    self.state.store(.exited, .release);
                    return;
                },
                .message => |maybe_msg| {
                    const msg = try maybe_msg;
                    switch (msg) {
                        .kill => |k| {
                            std.posix.kill(-self.pid, std.posix.SIG.KILL) catch {};
                            k.signal.post(io);
                            self.state.store(.exited, .release);
                        },
                    }
                    select.concurrent(.message, Select.getInboxMsg, .{ io, &self.inbox }) catch unreachable;
                },
            }
        }
    }
};

const Select = union(enum) {
    exited: std.process.Child.WaitError!std.process.Child.Term,
    message: std.Io.Cancelable!RiverProcess.Message,

    fn waitChild(io: std.Io, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
        return child.wait(io);
    }

    fn getInboxMsg(io: std.Io, queue: *std.Io.Queue(RiverProcess.Message)) std.Io.Cancelable!RiverProcess.Message {
        return queue.getOne(io) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.Closed => return error.Canceled,
        };
    }
};

fn drainSelect(select: *std.Io.Select(Select), io: std.Io) void {
    while (select.cancel()) |event| switch (event) {
        .exited => {},
        .message => |maybe_msg| if (maybe_msg) |msg| switch (msg) {
            inline else => |m| m.signal.post(io),
        } else |_| {},
    };
}

fn drainInbox(inbox: *std.Io.Queue(RiverProcess.Message), io: std.Io) void {
    var buf: [16]RiverProcess.Message = undefined;
    while (true) {
        const n = inbox.getUncancelable(io, &buf, 0) catch break;
        if (n == 0) break;
        for (buf[0..n]) |msg| switch (msg) {
            inline else => |m| m.signal.post(io),
        };
    }
}
