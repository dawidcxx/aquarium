const std = @import("std");

pub const Uuid = @import("Uuid.zig").Uuid;

test "util" {
    std.testing.refAllDecls(@This());
}
