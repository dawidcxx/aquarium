const std = @import("std");
const mcp = @import("root.zig");
const testing = std.testing;
const io = testing.io;

const Context = struct {
    started: std.Io.Event = .unset,
    stopped: std.Io.Event = .unset,

    fn wait(self: *Context, req: mcp.Request) !mcp.Response {
        self.started.set(req.io);
        defer self.stopped.set(req.io);
        var blocked: std.Io.Event = .unset;
        try blocked.wait(req.io);
        unreachable;
    }

    fn echo(_: *Context, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { text: []const u8 });
        return req.toolResult(args);
    }

    fn fail(_: *Context, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        return req.toolError("Input device unavailable");
    }
};

test "stdio discovery, concurrent tool dispatch, cancellation and EOF" {
    const linux = std.os.linux;
    var pair: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC,
        0,
        &pair,
    )));
    const client: std.Io.File = .{ .handle = pair[0], .flags = .{ .nonblocking = false } };
    defer client.close(io);
    const peer: std.Io.File = .{ .handle = pair[1], .flags = .{ .nonblocking = false } };
    defer peer.close(io);

    var context: Context = .{};
    const Server = mcp.Server(Context);
    const server: Server = .{
        .context = &context,
        .name = "test",
        .version = "1",
        .methods = &.{.{ .name = "wait", .handle = Context.wait }},
        .tools = &.{
            .{
                .name = "echo",
                .description = "Echo a string",
                .input_schema =
                \\{"type":"object","properties":{"text":{"type":"string"}}}
                ,
                .handle = Context.echo,
            },
            .{
                .name = "fail",
                .description = "Report an execution failure",
                .handle = Context.fail,
            },
        },
    };
    var task = try io.concurrent(Server.run, .{ server, io, testing.allocator, peer, peer });
    defer task.cancel(io) catch {};
    var buffer: [4096]u8 = undefined;
    var reader = client.readerStreaming(io, &buffer);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try client.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"tester","version":"1"}}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list"}
        \\
    );
    const init = try receive(&reader.interface, arena.allocator());
    try testing.expect(init.object.get("result").?.object.get("capabilities").?.object.get("tools").? == .object);
    const list = try receive(&reader.interface, arena.allocator());
    const tool = list.object.get("result").?.object.get("tools").?.array.items[0].object;
    try testing.expectEqualStrings("echo", tool.get("name").?.string);
    try testing.expect(tool.get("inputSchema").? == .object);

    try client.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":"pending","method":"wait"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"a\nb"}}}
        \\
    );
    try context.started.wait(io);
    const echo = try receive(&reader.interface, arena.allocator());
    try testing.expectEqual(2, echo.object.get("id").?.integer);
    const data = echo.object.get("result").?.object.get("structuredContent").?;
    try testing.expectEqualStrings("a\nb", data.object.get("text").?.string);

    try client.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fail","arguments":{}}}
        \\
    );
    const failed = try receive(&reader.interface, arena.allocator());
    try testing.expectEqual(3, failed.object.get("id").?.integer);
    try testing.expect(!failed.object.contains("error"));
    const failure = failed.object.get("result").?.object;
    try testing.expect(failure.get("isError").?.bool);
    try testing.expectEqualStrings("Input device unavailable", failure.get("content").?.array.items[0].object.get("text").?.string);

    try client.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo","arguments":{}}}
        \\
    );
    const invalid = try receive(&reader.interface, arena.allocator());
    try testing.expectEqual(4, invalid.object.get("id").?.integer);
    try testing.expectEqual(-32602, invalid.object.get("error").?.object.get("code").?.integer);

    try client.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"pending"}}
        \\not json
        \\{"jsonrpc":"2.0","id":"next","method":"ping"}
        \\
    );
    try context.stopped.wait(io);
    const bad = try receive(&reader.interface, arena.allocator());
    try testing.expectEqual(-32700, bad.object.get("error").?.object.get("code").?.integer);
    const ping = try receive(&reader.interface, arena.allocator());
    try testing.expectEqualStrings("next", ping.object.get("id").?.string);
    try testing.expectEqual(0, linux.shutdown(client.handle, linux.SHUT.WR));
    try task.await(io);
}

fn receive(reader: *std.Io.Reader, arena: std.mem.Allocator) !std.json.Value {
    const line = try reader.takeDelimiter('\n') orelse return error.EndOfStream;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{ .allocate = .alloc_always });
}
