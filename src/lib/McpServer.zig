const std = @import("std");
const mcp = @import("mcp");
const RiverConnection = @import("river").RiverConnection;
const ProgramOptions = @import("ProgramOptions.zig").ProgramOptions;
const XdgRuntimeDir = @import("XdgRuntimeDir.zig").XdgRuntimeDir;

pub const McpServer = struct {
    pub const RunError = mcp.RunError;
    const Server = mcp.Server(McpServer);

    river: *RiverConnection,
    options: ProgramOptions,

    pub fn run(self: *McpServer, io: std.Io, gpa: std.mem.Allocator) RunError!void {
        const server: Server = .{
            .context = self,
            .name = "aqua",
            .version = "0.0.0",
            .tools = &.{
                .{
                    .name = "session_info",
                    .description = "Get the headless session's Wayland display and runtime directory.",
                    .handle = sessionInfo,
                },
            },
        };
        try server.run(io, gpa, .stdin(), .stdout());
    }

    fn sessionInfo(self: *McpServer, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        try self.river.ready.wait(req.io);
        return req.toolResult(.{
            .mode = @tagName(self.options.mode),
            .wayland_display = XdgRuntimeDir.display,
            .xdg_runtime_dir = self.options.xdg_runtime_dir.path,
        });
    }
};
