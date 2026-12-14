const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");

const lib = @import("lib");
const river = @import("river");
const McpServer = @import("mcp").McpServer;
const process_supervisor = @import("process_supervisor");
const vision = @import("vision");
const stream = @import("stream");
const accessibility = @import("accessibility");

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
        switch (err) {
            error.InvalidStreamAddress => logger.err("--stream requires a numeric IPv4:port or [IPv6]:port (port 1–65535)", .{}),
            error.InvalidStreamFps => logger.err("--stream-fps requires an integer from 1 to 60", .{}),
            error.StreamFpsRequiresStream => logger.err("--stream-fps requires --stream", .{}),
            error.InvalidStreamOrigin => logger.err("--stream-origin requires https://hostname with no port or path", .{}),
            error.StreamOriginRequiresStream => logger.err("--stream-origin requires --stream", .{}),
            error.MissingValue => logger.err("missing option value", .{}),
            else => {},
        }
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
        .clients => |result| try result,
        .vision => |result| try result,
        .stream => |result| try result,
        .accessibility => |result| try result,
        .mcp => |result| try result,
    }
}

const SessionEvent = union(enum) {
    shutdown: std.Io.Cancelable!std.posix.SIG,
    river: river.RiverProcess.RunError!std.process.Child.Term,
    wayland: river.RiverConnection.RunError!void,
    clients: process_supervisor.RunError!void,
    vision: vision.RunError!void,
    stream: stream.RunError!void,
    accessibility: accessibility.RunError!void,
    mcp: McpServer.RunError!void,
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
    var listener = if (program_options.stream) |bind_address| blk: {
        const bound = stream.listen(io, bind_address) catch |err| {
            logger.err("cannot bind desktop stream to {f}: {t}", .{ bind_address, err });
            return err;
        };
        logger.info("desktop stream listening at http://{f}/", .{bound.socket.address});
        break :blk bound;
    } else null;
    defer if (listener) |*bound| bound.deinit(io);

    var interrupt = try zio.Signal.init(.interrupt);
    defer interrupt.deinit();
    var terminate = try zio.Signal.init(.terminate);
    defer terminate.deinit();
    var hangup = try zio.Signal.init(.hangup);
    defer hangup.deinit();

    var bus = lib.AppEventBus.init(gpa);
    var connection: river.RiverConnection = .{ .bus = &bus };
    const path = try program_options.xdg_runtime_dir.waylandSocketPath(gpa);
    defer gpa.free(path);
    var session: lib.Session = .{
        .mode = program_options.mode,
        .wayland_display = lib.XdgRuntimeDir.display,
        .xdg_runtime_dir = program_options.xdg_runtime_dir.path,
    };
    defer session.programs.deinit(gpa);
    var server: McpServer = .{ .session = &session, .bus = &bus };

    const address = try std.fmt.allocPrintSentinel(gpa, "unix:path={s}/atspi", .{session.xdg_runtime_dir}, 0);
    defer gpa.free(address);
    var select_buf: [8]SessionEvent = undefined;
    var select: std.Io.Select(SessionEvent) = .init(io, &select_buf);
    defer select.cancelDiscard();

    try select.concurrent(.shutdown, waitForShutdown, .{ &interrupt, &terminate, &hangup });
    try select.concurrent(.river, river.RiverProcess.run, .{ io, gpa, parent_env, program_options });
    try select.concurrent(.wayland, river.RiverConnection.run, .{ &connection, io, gpa, path, &session.ready });
    try select.concurrent(.clients, process_supervisor.run, .{ &bus, io, gpa, parent_env, &session });
    try select.concurrent(.vision, vision.run, .{ &bus, io, gpa, path, program_options.ocr_backend == .gpu });
    if (listener) |bound| try select.concurrent(.stream, stream.run, .{ io, gpa, bound, &bus, &session.ready, path, program_options.stream_fps, program_options.stream_origin });
    try select.concurrent(.accessibility, accessibility.run, .{ &bus, io, gpa, parent_env, &session, address });
    try select.concurrent(.mcp, McpServer.run, .{ &server, io, gpa });

    return select.await();
}
