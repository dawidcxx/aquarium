const std = @import("std");
const Io = std.Io;
const json = std.json;

pub const Response = struct {
    bytes: []const u8,
};

/// The request arena owns the parameters and response until the server writes it.
pub const Request = struct {
    io: Io,
    arena: std.mem.Allocator,
    id: json.Value = .null,
    params: json.ObjectMap = .empty,

    pub fn decode(self: Request, comptime Params: type) !Params {
        return json.parseFromValueLeaky(Params, self.arena, .{ .object = self.params }, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidParams,
        };
    }

    pub fn result(self: Request, value: anytype) !Response {
        return encode(self.arena, .{ .jsonrpc = "2.0", .id = self.id, .result = value });
    }

    pub fn toolResult(self: Request, value: anytype) !Response {
        const text = try json.Stringify.valueAlloc(self.arena, value, .{});
        return self.result(.{
            .resultType = "complete",
            .content = .{.{ .type = "text", .text = text }},
            .structuredContent = value,
            .isError = false,
        });
    }

    pub fn toolImage(self: Request, metadata: anytype, mime_type: []const u8, image: []const u8) !Response {
        const encoder = std.base64.standard.Encoder;
        const data = try self.arena.alloc(u8, encoder.calcSize(image.len));
        _ = encoder.encode(data, image);
        const text = try json.Stringify.valueAlloc(self.arena, metadata, .{});
        return self.result(.{
            .resultType = "complete",
            .content = .{
                .{ .type = "text", .text = text },
                .{ .type = "image", .mimeType = mime_type, .data = data },
            },
            .structuredContent = metadata,
            .isError = false,
        });
    }

    /// An expected tool execution failure, distinct from a JSON-RPC error.
    pub fn toolError(self: Request, message: []const u8) !Response {
        return self.result(.{
            .resultType = "complete",
            .content = .{.{ .type = "text", .text = message }},
            .isError = true,
        });
    }

    pub fn failure(self: Request, code: i32, message: []const u8) !Response {
        return encode(self.arena, .{
            .jsonrpc = "2.0",
            .id = self.id,
            .@"error" = .{ .code = code, .message = message },
        });
    }

    fn encode(arena: std.mem.Allocator, value: anytype) !Response {
        var buffer = Io.Writer.Allocating.init(arena);
        json.Stringify.value(value, .{}, &buffer.writer) catch return error.OutOfMemory;
        buffer.writer.writeByte('\n') catch return error.OutOfMemory;
        return .{ .bytes = buffer.written() };
    }
};

pub fn string(object: json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

pub fn sameId(a: json.Value, b: json.Value) bool {
    return switch (a) {
        .integer => b == .integer and a.integer == b.integer,
        .string => b == .string and std.mem.eql(u8, a.string, b.string),
        else => false,
    };
}
