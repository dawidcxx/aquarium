const std = @import("std");

pub const ProgramOptions = @import("ProgramOptions.zig").ProgramOptions;
pub const RiverProcess = @import("RiverProcess.zig").RiverProcess;
pub const RiverConnection = @import("RiverConnection.zig").RiverConnection;
pub const WaylandClient = @import("WaylandClient.zig").WaylandClient;
pub const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

test "lib" {
    std.testing.refAllDecls(@This());
}
