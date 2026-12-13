const std = @import("std");

pub const AppEventBus = @import("AppEventBus.zig").AppEventBus;
pub const ProgramOptions = @import("ProgramOptions.zig").ProgramOptions;
pub const Session = @import("Session.zig").Session;
pub const Programs = @import("Programs.zig");
pub const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

test "lib" {
    std.testing.refAllDecls(@This());
}
pub const desktop = @import("Desktop.zig");
