const std = @import("std");
const Io = std.Io;
const json = std.json;
const rpc = @import("rpc.zig");
const transport = @import("transport.zig");
const eql = std.mem.eql;

pub const Request = rpc.Request;
pub const Response = rpc.Response;
pub const RunError = transport.RunError;

test {
    _ = @import("tests.zig");
}

const ToolInfo = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: json.Value,
};

pub fn Server(comptime Context: type) type {
    return struct {
        const Self = @This();
        const Route = union(enum) { reply: Response, call: Handler };

        /// Handlers run concurrently. Methods receive params; tools receive arguments.
        pub const Handler = *const fn (*Context, Request) anyerror!Response;
        pub const Method = struct { name: []const u8, handle: Handler };
        pub const Tool = struct {
            name: []const u8,
            description: []const u8,
            input_schema: []const u8 =
                \\{"type":"object","properties":{},"additionalProperties":false}
            ,
            handle: Handler,
        };

        context: *Context,
        name: []const u8,
        version: []const u8,
        methods: []const Method = &.{},
        tools: []const Tool = &.{},

        pub fn run(self: Self, io: Io, gpa: std.mem.Allocator, input: Io.File, output: Io.File) RunError!void {
            var session: transport.Transport(Self) = .{ .server = self, .io = io, .gpa = gpa, .output = output };
            try session.run(input);
        }

        pub fn route(self: Self, method: []const u8, req: *Request) !Route {
            if (eql(u8, method, "tools/call")) {
                const name = rpc.string(req.params, "name") orelse
                    return .{ .reply = try req.failure(-32602, "Missing tool name") };
                const args = req.params.get("arguments") orelse json.Value{ .object = .empty };
                if (args != .object) return .{ .reply = try req.failure(-32602, "Invalid arguments") };
                req.params = args.object;
                for (self.tools) |tool| {
                    if (eql(u8, name, tool.name)) return .{ .call = tool.handle };
                }
                return .{ .reply = try req.failure(-32602, "Unknown tool") };
            }
            for (self.methods) |entry| {
                if (eql(u8, method, entry.name)) return .{ .call = entry.handle };
            }
            return .{ .reply = try self.builtin(method, req.*) };
        }

        fn builtin(self: Self, method: []const u8, req: Request) !Response {
            const info = .{ .name = self.name, .version = self.version };
            const caps = .{ .tools = struct {}{} };
            if (eql(u8, method, "initialize")) {
                const version = rpc.string(req.params, "protocolVersion") orelse
                    return req.failure(-32602, "Missing protocolVersion");
                return req.result(.{
                    .protocolVersion = if (eql(u8, version, "2025-06-18")) version else "2025-11-25",
                    .capabilities = caps,
                    .serverInfo = info,
                });
            }
            if (eql(u8, method, "server/discover")) return req.result(.{
                .resultType = "complete",
                .supportedVersions = .{"2026-07-28"},
                .capabilities = caps,
                ._meta = .{ .@"io.modelcontextprotocol/serverInfo" = info },
                .cacheScope = "public",
                .ttlMs = 3600000,
            });
            if (eql(u8, method, "ping")) return req.result(.{ .resultType = "complete" });
            if (eql(u8, method, "tools/list")) {
                const tools = try req.arena.alloc(ToolInfo, self.tools.len);
                for (tools, self.tools) |*item, tool| {
                    item.* = .{
                        .name = tool.name,
                        .description = tool.description,
                        .inputSchema = json.parseFromSliceLeaky(json.Value, req.arena, tool.input_schema, .{}) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return req.failure(-32603, "Invalid tool schema"),
                        },
                    };
                }
                return req.result(.{ .resultType = "complete", .tools = tools });
            }
            return req.failure(-32601, "Method not found");
        }
    };
}
