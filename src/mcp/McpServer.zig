const std = @import("std");
const mcp = @import("stdx_mcp");
const lib = @import("lib");

pub const McpServer = struct {
    pub const RunError = mcp.RunError;
    const Server = mcp.Server(McpServer);

    session: *lib.Session,
    bus: *lib.AppEventBus,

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
                .{
                    .name = "spawn_client",
                    .description = "Launch a process with the Aquarium Wayland environment and return its PID without waiting for a window.",
                    .input_schema =
                    \\{"type":"object","properties":{"argv":{"type":"array","items":{"type":"string"},"minItems":1,"description":"Executable followed by its arguments. No shell is used."}},"required":["argv"],"additionalProperties":false}
                    ,
                    .handle = spawnClient,
                },
                .{
                    .name = "mouse_move",
                    .description = "Move the pointer on the virtual display using absolute normalized coordinates (0 to 1, origin top-left). Acknowledges queued input, not application processing.",
                    .input_schema =
                    \\{"type":"object","properties":{"x":{"type":"number","minimum":0,"maximum":1},"y":{"type":"number","minimum":0,"maximum":1}},"required":["x","y"],"additionalProperties":false}
                    ,
                    .handle = mouseMove,
                },
            },
        };
        try server.run(io, gpa, .stdin(), .stdout());
    }

    fn sessionInfo(self: *McpServer, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        try self.session.ready.wait(req.io);
        return req.toolResult(.{
            .mode = @tagName(self.session.mode),
            .wayland_display = self.session.wayland_display,
            .xdg_runtime_dir = self.session.xdg_runtime_dir,
        });
    }

    fn spawnClient(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(lib.AppEventBus.Spawn);
        const pid = self.bus.spawnClient(req.io, args) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            error.InvalidArguments => return error.InvalidParams,
            else => return req.toolError(try std.fmt.allocPrint(req.arena, "Client launch failed: {t}", .{err})),
        };
        return req.toolResult(.{ .pid = pid });
    }

    fn mouseMove(self: *McpServer, req: mcp.Request) !mcp.Response {
        const position = try req.decode(lib.AppEventBus.MouseMove);
        self.bus.mouseMove(req.io, position) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            error.InvalidCoordinates => return error.InvalidParams,
            else => return req.toolError(try std.fmt.allocPrint(req.arena, "Pointer movement failed: {t}", .{err})),
        };
        return req.toolResult(.{ .queued = true });
    }
};
