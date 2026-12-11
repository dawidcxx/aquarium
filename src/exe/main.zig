const std = @import("std");

const lib = @import("lib");

const logger = std.log.scoped(.aquarium);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    const options = switch (lib.ProgramOptions.parse(argv) catch |err| {
        try std.Io.File.stderr().writeStreamingAll(io, lib.ProgramOptions.help_text);
        return err;
    }) {
        .help => {
            try std.Io.File.stdout().writeStreamingAll(io, lib.ProgramOptions.help_text);
            return;
        },
        .options => |options| options,
    };

    logger.info("Starting with ProgramOptions {{ mode=.{s}, river_path='{s}' }}", .{ @tagName(options.mode), options.river_path });

    const configured_xdg_runtime = init.environ_map.get("XDG_RUNTIME_DIR");

    const xdg_runtime_dir = try lib.XdgRuntimeDir.create(alloc, io, configured_xdg_runtime);
    defer xdg_runtime_dir.deinit(alloc, io);
}
