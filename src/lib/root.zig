const std = @import("std");

pub const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

test "lib" {
    std.testing.refAllDecls(@This());
}
