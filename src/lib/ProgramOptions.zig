const std = @import("std");

const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

pub const ProgramOptions = struct {
    mode: Mode = .headless,
    ocr_backend: OcrBackend = .gpu,
    river_path: []const u8 = "river",
    xdg_runtime_dir: XdgRuntimeDir,

    pub const Mode = enum { headless, nested, drm };
    pub const OcrBackend = enum { cpu, gpu };

    pub const ParseError = error{
        MissingValue,
        InvalidMode,
        InvalidOcrBackend,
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
            } else {
                return error.UnknownOption;
            }
        }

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
            .xdg_runtime_dir = xdg_runtime_dir,
        } };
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
            try std.testing.expect(std.mem.indexOf(u8, options.xdg_runtime_dir.path, "/aqua-") != null);
            try std.testing.expect(options.xdg_runtime_dir.path.len > "/tmp/aqua-".len);
        },
        .help => return error.TestUnexpectedResult,
    }
}
