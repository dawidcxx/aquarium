const std = @import("std");

const assert = std.debug.assert;

const ProgramOptions = @import("./ProgramOptions.zig").ProgramOptions;

const log = std.log.scoped(.aquarium_river_process);

pub const RiverProcess = struct {
    env: std.process.Environ.Map,
    river_path: []const u8,

    child: std.process.Child,
    pid: std.posix.pid_t,
    term: ?std.process.Child.Term = null,
    state: std.atomic.Value(State) = .init(.unspawned),

    const Self = @This();

    const State = enum(u8) { unspawned, spawned, polling, exited };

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
        };
    }

    pub fn deinit(self: *Self, io: std.Io) void {
        switch (self.state.load(.acquire)) {
            .unspawned, .exited => {},
            .spawned, .polling => self.child.kill(io),
        }
        self.env.deinit();
    }

    pub fn killAsync(self: *Self) void {
        switch (self.state.load(.acquire)) {
            .unspawned, .exited => {},
            .spawned, .polling => std.posix.kill(-self.pid, std.posix.SIG.KILL) catch {},
        }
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
        defer self.state.store(.exited, .release);
        defer self.child.kill(io);

        self.term = self.child.wait(io) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => {
                log.err("failed to wait on river: {}", .{e});
                return;
            },
        };
        log.info("river exited ({t})", .{std.meta.activeTag(self.term.?)});
    }
};
