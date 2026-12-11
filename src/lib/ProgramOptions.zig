const std = @import("std");

pub const ProgramOptions = struct {
    mode: Mode = .headless,
    river_path: []const u8 = "river",

    pub const Mode = enum { headless, nested, drm };

    pub const ParseError = error{
        MissingValue,
        InvalidMode,
        UnknownOption,
    };

    pub const ParseResult = union(enum) {
        options: ProgramOptions,
        help,
    };

    pub fn parse(argv: []const [:0]const u8) ParseError!ParseResult {
        var options: ProgramOptions = .{};

        var i: usize = 1;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];

            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                return .help;
            }

            if (std.mem.eql(u8, arg, "--mode")) {
                i += 1;
                if (i >= argv.len) return error.MissingValue;
                options.mode = std.meta.stringToEnum(Mode, argv[i]) orelse
                    return error.InvalidMode;
            } else if (std.mem.startsWith(u8, arg, "--mode=")) {
                options.mode = std.meta.stringToEnum(Mode, arg["--mode=".len..]) orelse
                    return error.InvalidMode;
            } else if (std.mem.eql(u8, arg, "--river-path")) {
                i += 1;
                if (i >= argv.len) return error.MissingValue;
                options.river_path = argv[i];
            } else if (std.mem.startsWith(u8, arg, "--river-path=")) {
                options.river_path = arg["--river-path=".len..];
            } else {
                return error.UnknownOption;
            }
        }

        return .{ .options = options };
    }

    pub fn printHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(help_text);
    }

    pub const help_text =
        \\Usage: aqua [options]
        \\
        \\Options:
        \\  -h, --help                Show this help message and exit
        \\      --mode <mode>         Compositor backend: headless, nested, drm
        \\                            (default: headless)
        \\      --river-path <path>   Path to the river executable
        \\                            (default: find "river" in $PATH)
        \\
    ;
};

test "parse defaults" {
    const argv = [_][:0]const u8{"aqua"};

    switch (try ProgramOptions.parse(&argv)) {
        .options => |options| {
            try std.testing.expectEqual(ProgramOptions.Mode.headless, options.mode);
            try std.testing.expectEqualStrings("river", options.river_path);
        },
        .help => return error.TestUnexpectedResult,
    }
}

test "parse mode and river path" {
    const argv = [_][:0]const u8{
        "aqua",
        "--mode=nested",
        "--river-path",
        "/tmp/river",
    };

    switch (try ProgramOptions.parse(&argv)) {
        .options => |options| {
            try std.testing.expectEqual(ProgramOptions.Mode.nested, options.mode);
            try std.testing.expectEqualStrings("/tmp/river", options.river_path);
        },
        .help => return error.TestUnexpectedResult,
    }
}

test "parse help" {
    const argv = [_][:0]const u8{ "aqua", "-h" };

    switch (try ProgramOptions.parse(&argv)) {
        .help => {},
        .options => return error.TestUnexpectedResult,
    }
}

test "reject invalid mode" {
    const argv = [_][:0]const u8{ "aqua", "--mode", "wat" };
    try std.testing.expectError(error.InvalidMode, ProgramOptions.parse(&argv));
}

test "reject missing value" {
    const argv = [_][:0]const u8{ "aqua", "--river-path" };
    try std.testing.expectError(error.MissingValue, ProgramOptions.parse(&argv));
}

test "reject unknown option" {
    const argv = [_][:0]const u8{ "aqua", "--wat" };
    try std.testing.expectError(error.UnknownOption, ProgramOptions.parse(&argv));
}
