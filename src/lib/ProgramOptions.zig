const std = @import("std");

const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

pub const ProgramOptions = struct {
    mode: Mode = .headless,
    ocr_backend: OcrBackend = .gpu,
    river_path: []const u8 = "river",
    stream: ?std.Io.net.IpAddress = null,
    stream_fps: u8 = 15,
    stream_origin: ?[]const u8 = null,
    xdg_runtime_dir: XdgRuntimeDir,

    pub const Mode = enum { headless, nested, drm };
    pub const OcrBackend = enum { cpu, gpu };

    pub const ParseError = error{
        MissingValue,
        InvalidMode,
        InvalidOcrBackend,
        InvalidStreamAddress,
        InvalidStreamFps,
        StreamFpsRequiresStream,
        InvalidStreamOrigin,
        StreamOriginRequiresStream,
        UnknownOption,
    };

    pub const ParseResult = union(enum) {
        options: ProgramOptions,
        help,
    };

    pub fn createFromArgsAndEnv(
        gpa: std.mem.Allocator,
        io: std.Io,
        argv: []const [:0]const u8,
        environ_map: *const std.process.Environ.Map,
    ) !ParseResult {
        var mode: Mode = .headless;
        var river_path: []const u8 = "river";
        var stream: ?std.Io.net.IpAddress = null;
        var stream_fps: ?u8 = null;
        var stream_origin: ?[]const u8 = null;

        var i: usize = 1;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];

            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                return .help;
            }

            if (std.mem.eql(u8, arg, "--mode")) {
                i += 1;
                if (i >= argv.len) return error.MissingValue;
                mode = std.meta.stringToEnum(Mode, argv[i]) orelse
                    return error.InvalidMode;
            } else if (std.mem.startsWith(u8, arg, "--mode=")) {
                mode = std.meta.stringToEnum(Mode, arg["--mode=".len..]) orelse
                    return error.InvalidMode;
            } else if (std.mem.eql(u8, arg, "--river-path")) {
                i += 1;
                if (i >= argv.len) return error.MissingValue;
                river_path = argv[i];
            } else if (std.mem.startsWith(u8, arg, "--river-path=")) {
                river_path = arg["--river-path=".len..];
            } else if (std.mem.eql(u8, arg, "--stream") or std.mem.startsWith(u8, arg, "--stream=")) {
                stream = try parseStreamAddress(try optionValue(argv, &i, "--stream"));
            } else if (std.mem.eql(u8, arg, "--stream-fps") or std.mem.startsWith(u8, arg, "--stream-fps=")) {
                const value = try optionValue(argv, &i, "--stream-fps");
                if (!decimal(value)) return error.InvalidStreamFps;
                const fps = std.fmt.parseInt(u8, value, 10) catch return error.InvalidStreamFps;
                if (fps < 1 or fps > 60) return error.InvalidStreamFps;
                stream_fps = fps;
            } else if (std.mem.eql(u8, arg, "--stream-origin") or std.mem.startsWith(u8, arg, "--stream-origin=")) {
                const value = try optionValue(argv, &i, "--stream-origin");
                const prefix = "https://";
                if (!std.mem.startsWith(u8, value, prefix)) return error.InvalidStreamOrigin;
                std.Io.net.HostName.validate(value[prefix.len..]) catch return error.InvalidStreamOrigin;
                stream_origin = value;
            } else {
                return error.UnknownOption;
            }
        }
        if (stream == null and stream_fps != null) return error.StreamFpsRequiresStream;
        if (stream == null and stream_origin != null) return error.StreamOriginRequiresStream;

        const ocr_backend = std.meta.stringToEnum(OcrBackend, environ_map.get("AQUARIUM_OCR_BACKEND") orelse "gpu") orelse {
            std.log.err("AQUARIUM_OCR_BACKEND must be cpu or gpu", .{});
            return error.InvalidOcrBackend;
        };
        const xdg_runtime_dir = try XdgRuntimeDir.create(
            gpa,
            io,
            environ_map.get("XDG_RUNTIME_DIR"),
        );

        return .{ .options = .{
            .mode = mode,
            .ocr_backend = ocr_backend,
            .river_path = river_path,
            .stream = stream,
            .stream_fps = stream_fps orelse 15,
            .stream_origin = stream_origin,
            .xdg_runtime_dir = xdg_runtime_dir,
        } };
    }

    fn optionValue(argv: []const [:0]const u8, i: *usize, name: []const u8) ParseError![]const u8 {
        const arg = argv[i.*];
        if (arg.len > name.len) return arg[name.len + 1 ..];
        i.* += 1;
        if (i.* == argv.len or std.mem.startsWith(u8, argv[i.*], "--")) return error.MissingValue;
        return argv[i.*];
    }

    fn decimal(value: []const u8) bool {
        if (value.len == 0) return false;
        for (value) |digit| if (!std.ascii.isDigit(digit)) return false;
        return true;
    }

    fn parseStreamAddress(value: []const u8) ParseError!std.Io.net.IpAddress {
        const separator = std.mem.lastIndexOfScalar(u8, value, ':') orelse return error.InvalidStreamAddress;
        if (!decimal(value[separator + 1 ..])) return error.InvalidStreamAddress;
        const address = std.Io.net.IpAddress.parseLiteral(value) catch return error.InvalidStreamAddress;
        if (address.getPort() == 0) return error.InvalidStreamAddress;
        return address;
    }

    pub fn deinit(self: ProgramOptions, gpa: std.mem.Allocator, io: std.Io) void {
        self.xdg_runtime_dir.deinit(gpa, io);
    }

    pub fn printHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(help_text);
    }

    pub const help_text =
        \\Usage: aquarium [options]
        \\
        \\Options:
        \\  -h, --help                Show this help message and exit
        \\      --mode <mode>         Compositor backend: headless, nested, drm
        \\                            (default: headless)
        \\      --river-path <path>   Path to the river executable
        \\                            (default: find "river" in $PATH)
        \\      --stream <ip:port>    Serve a read-only desktop viewer (IPv6: [ip]:port)
        \\      --stream-fps <1-60>   Frame rate ceiling (default: 15; requires --stream)
        \\      --stream-origin <https://hostname>
        \\                            Allow this HTTPS viewer origin through a reverse proxy
        \\
        \\Environment:
        \\  AQUARIUM_OCR_BACKEND      Text and UI detection: gpu (default) or cpu
        \\
    ;
};

test "parse defaults" {
    const argv = [_][:0]const u8{"aqua"};

    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();

    switch (try ProgramOptions.createFromArgsAndEnv(std.testing.allocator, std.testing.io, &argv, &environ_map)) {
        .options => |options| {
            defer options.deinit(std.testing.allocator, std.testing.io);

            try std.testing.expectEqual(ProgramOptions.Mode.headless, options.mode);
            try std.testing.expectEqual(ProgramOptions.OcrBackend.gpu, options.ocr_backend);
            try std.testing.expectEqualStrings("river", options.river_path);
            try std.testing.expectEqual(null, options.stream);
            try std.testing.expectEqual(15, options.stream_fps);
            try std.testing.expectEqual(null, options.stream_origin);
            try std.testing.expect(std.mem.indexOf(u8, options.xdg_runtime_dir.path, "/aqua-") != null);
            try std.testing.expect(options.xdg_runtime_dir.path.len > "/tmp/aqua-".len);
        },
        .help => return error.TestUnexpectedResult,
    }
}

test "stream origin arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const parse = ProgramOptions.createFromArgsAndEnv;
    const options = (try parse(gpa, io, &.{ "aqua", "--stream=127.0.0.1:10666", "--stream-origin=https://viewer.example.org" }, &env)).options;
    defer options.deinit(gpa, io);
    try std.testing.expectEqualStrings("https://viewer.example.org", options.stream_origin.?);
    try std.testing.expectError(error.StreamOriginRequiresStream, parse(gpa, io, &.{ "aqua", "--stream-origin=https://viewer.example.org" }, &env));
    for ([_][:0]const u8{ "http://viewer.example.org", "https://viewer.example.org/", "https://user@viewer.example.org", "https://*" }) |origin| {
        try std.testing.expectError(error.InvalidStreamOrigin, parse(gpa, io, &.{ "aqua", "--stream=127.0.0.1:10666", "--stream-origin", origin }, &env));
    }
}

test "stream arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const ipv4 = (try ProgramOptions.createFromArgsAndEnv(gpa, io, &.{ "aqua", "--stream", "127.0.0.1:8080" }, &env)).options;
    defer ipv4.deinit(gpa, io);
    try std.testing.expectEqual(std.Io.net.IpAddress{ .ip4 = .loopback(8080) }, ipv4.stream.?);
    try std.testing.expectEqual(15, ipv4.stream_fps);
    const ipv6 = (try ProgramOptions.createFromArgsAndEnv(gpa, io, &.{ "aqua", "--stream-fps=60", "--stream=[::1]:8081" }, &env)).options;
    defer ipv6.deinit(gpa, io);
    try std.testing.expectEqual(std.Io.net.IpAddress{ .ip6 = .loopback(8081) }, ipv6.stream.?);
    try std.testing.expectEqual(60, ipv6.stream_fps);

    const parse = ProgramOptions.createFromArgsAndEnv;
    try std.testing.expectError(error.StreamFpsRequiresStream, parse(gpa, io, &.{ "aqua", "--stream-fps", "1" }, &env));
    try std.testing.expectError(error.MissingValue, parse(gpa, io, &.{ "aqua", "--stream" }, &env));
    for ([_][:0]const u8{ "0", "61", "-1", "1.5", "+5", "" }) |fps| {
        try std.testing.expectError(error.InvalidStreamFps, parse(gpa, io, &.{ "aqua", "--stream=127.0.0.1:8080", "--stream-fps", fps }, &env));
    }
    for ([_][:0]const u8{ "localhost:8080", "::1:8080", "[::1]", "127.0.0.1", "127.0.0.1:65536", "127.0.0.1:0" }) |address| {
        try std.testing.expectError(error.InvalidStreamAddress, parse(gpa, io, &.{ "aqua", "--stream", address }, &env));
    }
}
