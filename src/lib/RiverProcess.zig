const std = @import("std");

const ProgramOptions = @import("./ProgramOptions.zig").ProgramOptions;

pub const RiverProcess = struct {
    env: std.process.Environ.Map,

    pub fn initHeadless(
        gpa: std.mem.Allocator,
        parent_env: *const std.process.Environ.Map,
        program_options: ProgramOptions,
    ) !RiverProcess {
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

        return .{ .env = env };
    }

    pub fn deinit(self: *RiverProcess) void {
        self.env.deinit();
    }

    // pub fn spawn(
    //     gpa: std.mem.Allocator,
    //     io: std.Io,
    //     environ_map: *const std.process.Environ.Map,
    // ) !RiverProcess {
    //     var env = try environ_map.clone(gpa);
    //     defer env.deinit();

    //     try env.put("XDG_RUNTIME_DIR", options.runtime_dir);
    //     try env.put("XDG_CONFIG_HOME", options.config_dir);
    //     try env.put("WLR_BACKENDS", "headless");
    //     try env.put("WLR_HEADLESS_OUTPUTS", "1");
    //     try env.put("WLR_RENDERER", "gles2");
    //     try env.put("WLR_RENDERER_ALLOW_SOFTWARE", "1");
    //     try env.put("WLR_LIBINPUT_NO_DEVICES", "1");
    //     _ = env.swapRemove("WAYLAND_DISPLAY");
    //     _ = env.swapRemove("DISPLAY");

    //     const child = try std.process.spawn(io, .{
    //         .argv = &.{options.exe_path},
    //         .environ_map = &env,
    //         .stdin = .ignore,
    //         .stdout = .inherit,
    //         .stderr = .inherit,
    //         .pgid = 0,
    //     });

    //     return .{
    //         .child = child,
    //         .pid = child.id orelse return error.SpawnFailed,
    //     };
    // }
};
