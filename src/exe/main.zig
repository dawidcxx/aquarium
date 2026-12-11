const std = @import("std");
const builtin = @import("builtin");

const lib = @import("lib");

const logger = std.log.scoped(.aquarium);

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const is_debug = switch (builtin.optimize) {
        .debug => true,
        .safe, .fast, .small => false,
    };

    var safe_allocator: if (is_debug) std.heap.SafeAllocator else void =
        if (is_debug) .init(std.heap.page_allocator, .{}) else {};

    const alloc = if (is_debug)
        safe_allocator.allocator()
    else if (builtin.link_libc)
        std.heap.c_allocator
    else
        std.heap.smp_allocator;

    defer if (is_debug) {
        if (safe_allocator.deinit() != 0) std.process.exit(1);
    };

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
