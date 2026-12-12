const std = @import("std");
const builtin = @import("builtin");

const lib = @import("lib");
const stdx = @import("stdx");

const logger = std.log.scoped(.aqua);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const env_map = init.environ_map;

    // An inherited SIG_IGN would cause Linux to reap children automatically.
    std.posix.sigaction(.CHLD, &.{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);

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

    switch (try run(io, alloc, env_map, program_options)) {
        .shutdown => |signal| logger.info("received signal {t}, shutting down", .{try signal}),
        .river => |term| logger.info("river exited: {any}", .{try term}),
    }
}

const SessionEvent = union(enum) {
    shutdown: std.Io.File.ReadStreamingError!std.posix.SIG,
    river: lib.RiverProcess.RunError!std.process.Child.Term,
};

fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    parent_env: *const std.process.Environ.Map,
    program_options: lib.ProgramOptions,
) !SessionEvent {
    try stdx.signal.initCancelable(&.{ .INT, .TERM, .HUP });
    defer stdx.signal.deinit();

    var select_buf: [2]SessionEvent = undefined;
    var select: std.Io.Select(SessionEvent) = .init(io, &select_buf);
    defer select.cancelDiscard();

    try select.concurrent(.shutdown, stdx.signal.waitCancelable, .{io});
    try select.concurrent(.river, lib.RiverProcess.run, .{ io, gpa, parent_env, program_options });

    return select.await();
}
