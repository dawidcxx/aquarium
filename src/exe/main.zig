const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");

const lib = @import("lib");

const logger = std.log.scoped(.aqua);

pub fn main(init: std.process.Init) !void {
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

    const runtime = try zio.Runtime.init(alloc, .{});
    defer runtime.deinit();
    const io = runtime.io();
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
        .wayland => |result| try result,
        .mcp => |result| try result,
    }
}

const SessionEvent = union(enum) {
    shutdown: std.Io.Cancelable!std.posix.SIG,
    river: lib.RiverProcess.RunError!std.process.Child.Term,
    wayland: lib.RiverConnection.RunError!void,
    mcp: lib.McpServer.RunError!void,
};

fn waitForShutdown(interrupt: *zio.Signal, terminate: *zio.Signal, hangup: *zio.Signal) std.Io.Cancelable!std.posix.SIG {
    return switch (try zio.select(.{ .interrupt = interrupt, .terminate = terminate, .hangup = hangup })) {
        .interrupt => .INT,
        .terminate => .TERM,
        .hangup => .HUP,
    };
}

fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    parent_env: *const std.process.Environ.Map,
    program_options: lib.ProgramOptions,
) !SessionEvent {
    var interrupt = try zio.Signal.init(.interrupt);
    defer interrupt.deinit();
    var terminate = try zio.Signal.init(.terminate);
    defer terminate.deinit();
    var hangup = try zio.Signal.init(.hangup);
    defer hangup.deinit();

    var commands: [32]lib.RiverConnection.Command = undefined;
    var connection = lib.RiverConnection.init(&commands);
    const path = try program_options.xdg_runtime_dir.waylandSocketPath(gpa);
    defer gpa.free(path);
    var server: lib.McpServer = .{ .river = &connection, .options = program_options };

    var select_buf: [4]SessionEvent = undefined;
    var select: std.Io.Select(SessionEvent) = .init(io, &select_buf);
    defer select.cancelDiscard();

    try select.concurrent(.shutdown, waitForShutdown, .{ &interrupt, &terminate, &hangup });
    try select.concurrent(.river, lib.RiverProcess.run, .{ io, gpa, parent_env, program_options });
    try select.concurrent(.wayland, lib.RiverConnection.run, .{ &connection, io, gpa, path });
    try select.concurrent(.mcp, lib.McpServer.run, .{ &server, io, gpa });

    return select.await();
}
