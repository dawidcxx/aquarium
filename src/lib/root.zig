const std = @import("std");

pub const ProgramOptions = @import("ProgramOptions.zig").ProgramOptions;
pub const RiverProcess = @import("RiverProcess.zig").RiverProcess;
pub const RiverConnection = @import("river").RiverConnection;
pub const McpServer = @import("McpServer.zig").McpServer;
pub const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

test "lib" {
    std.testing.refAllDecls(@This());
}
