const std = @import("std");

pub const ProgramOptions = @import("ProgramOptions.zig").ProgramOptions;
pub const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

test "lib" {
    std.testing.refAllDecls(@This());
}
