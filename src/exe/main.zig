const std = @import("std");
const builtin = @import("builtin");

const lib = @import("lib");

const logger = std.log.scoped(.aquarium);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const env_map = init.environ_map;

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

    const program_options = switch (lib.ProgramOptions.createFromArgsAndEnv(
        alloc,
        io,
        argv,
        env_map,
    ) catch |err| {
        try std.Io.File.stderr().writeStreamingAll(io, lib.ProgramOptions.help_text);
        return err;
    }) {
        .help => {
            try std.Io.File.stdout().writeStreamingAll(io, lib.ProgramOptions.help_text);
            return;
        },
        .options => |options| options,
    };
    defer program_options.deinit(alloc, io);

    logger.info("Starting with ProgramOptions {{ mode=.{s}, river_path='{s}', xdg_runtime_dir='{s}' }}", .{
        @tagName(program_options.mode),
        program_options.river_path,
        program_options.xdg_runtime_dir.path,
    });

    var river_process: lib.RiverProcess = undefined;
    switch (program_options.mode) {
        .headless => try river_process.initHeadless(alloc, env_map, program_options),
        .drm, .nested => @panic("Not implemented"),
    }
    defer river_process.deinit(io);
}
