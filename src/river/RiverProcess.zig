const std = @import("std");
const stdx = @import("stdx");

const ProgramOptions = @import("lib").ProgramOptions;

pub const RiverProcess = struct {
    pub const RunError = stdx.process.RunSupervisedError || std.mem.Allocator.Error || error{UnsupportedMode};

    pub fn run(
        io: std.Io,
        gpa: std.mem.Allocator,
        parent_env: *const std.process.Environ.Map,
        options: ProgramOptions,
    ) RunError!std.process.Child.Term {
        if (options.mode != .headless) return error.UnsupportedMode;

        var env = try parent_env.clone(gpa);
        defer env.deinit();

        const config_path = try options.xdg_runtime_dir.configPath(gpa);
        defer gpa.free(config_path);

        try env.put("XDG_RUNTIME_DIR", options.xdg_runtime_dir.path);
        try env.put("XDG_CONFIG_HOME", config_path);

        _ = env.swapRemove("WAYLAND_DISPLAY");
        _ = env.swapRemove("DISPLAY");
        try env.put("WLR_BACKENDS", "headless");
        try env.put("WLR_HEADLESS_OUTPUTS", "1");
        try env.put("WLR_RENDERER", "gles2");
        try env.put("WLR_RENDERER_ALLOW_SOFTWARE", "1");
        try env.put("WLR_LIBINPUT_NO_DEVICES", "1");

        return stdx.process.runSupervised(io, .{
            // Only River's startup environment knows its allocated X display.
            .argv = &.{ options.river_path, "-c", "printf '%s\\n' \"${DISPLAY-}\" > \"$XDG_RUNTIME_DIR/x-display\"" },
            .stdout = .ignore,
            .environ_map = &env,
        });
    }
};
