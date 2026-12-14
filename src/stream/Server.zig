const std = @import("std");
const Io = std.Io;
const zio = @import("zio");
const Broadcast = @import("Broadcast.zig");
const Http = std.http.Server;
const WebSocket = Http.WebSocket;
const Network = zio.net.Stream;

const max_clients = 64;

pub fn run(listener: Io.net.Server, broadcast: *Broadcast, origin: ?[]const u8) !void {
    const io = broadcast.io;
    var server = listener;
    var clients: std.atomic.Value(usize) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);

    while (true) {
        const socket = server.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.BlockedByFirewall, error.ProtocolFailure => continue,
            // Give existing clients time to release resources without ending the MCP session.
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources, error.NetworkDown => {
                try Io.sleep(io, .fromMilliseconds(500), .awake);
                continue;
            },
            else => return err,
        };
        if (clients.load(.monotonic) >= max_clients) {
            socket.close(io);
            continue;
        }
        _ = clients.fetchAdd(1, .monotonic);
        group.concurrent(io, handleClient, .{ socket, broadcast, &clients, origin }) catch |err| {
            _ = clients.fetchSub(1, .monotonic);
            socket.close(io);
            return err;
        };
    }
}

fn handleClient(socket: Io.net.Stream, broadcast: *Broadcast, clients: *std.atomic.Value(usize), origin: ?[]const u8) Io.Cancelable!void {
    defer _ = clients.fetchSub(1, .monotonic);
    defer socket.close(broadcast.io);
    serve(socket, broadcast, origin) catch |err| {
        std.log.debug("desktop stream client ended: {t}", .{err});
    };
}

fn deadline(io: Io) zio.Timeout {
    return .fromStd(.{ .deadline = .{ .clock = .awake, .raw = Io.Clock.awake.now(io).addDuration(.fromSeconds(5)) } });
}

fn serve(socket: Io.net.Stream, broadcast: *Broadcast, origin: ?[]const u8) !void {
    const io = broadcast.io;
    var input_buffer: [8192]u8 = undefined;
    var output_buffer: [4096]u8 = undefined;
    var reader = Network.Reader.fromStd(socket, io, &input_buffer);
    var writer = Network.Writer.fromStd(socket, io, &output_buffer);
    reader.setTimeout(deadline(io));
    var http = Http.init(&reader.interface, &writer.interface);
    var request = try http.receiveHead();
    writer.setTimeout(deadline(io));

    if (request.head.method != .GET)
        return request.respond("GET required\n", .{ .status = .method_not_allowed, .keep_alive = false });
    if (std.mem.eql(u8, request.head.target, "/")) {
        return request.respond(@embedFile("viewer.html"), .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
                .{ .name = "x-frame-options", .value = "DENY" },
            },
        });
    }
    if (!std.mem.eql(u8, request.head.target, "/stream"))
        return request.respond("Not found\n", .{ .status = .not_found, .keep_alive = false });
    const key = upgradeKey(&request, origin) catch |err| switch (err) {
        error.InvalidOrigin => return request.respond("Origin rejected\n", .{ .status = .forbidden, .keep_alive = false }),
        error.InvalidUpgrade => return request.respond("Invalid WebSocket upgrade\n", .{ .status = .bad_request, .keep_alive = false }),
    };
    var ws = try request.respondWebSocket(.{ .key = key });
    try ws.flush();

    broadcast.subscribe();
    defer broadcast.unsubscribe();
    var connection: Connection = .{ .io = io, .ws = ws, .reader = &reader, .writer = &writer };
    const Event = union(enum) { reader: void, writer: void };
    var results: [2]Event = undefined;
    var select: Io.Select(Event) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.reader, Connection.receive, .{&connection});
    try select.concurrent(.writer, Connection.sendFrames, .{ &connection, broadcast });
    _ = try select.await();
}

fn upgradeKey(request: *const Http.Request, allowed_origin: ?[]const u8) error{ InvalidUpgrade, InvalidOrigin }![]const u8 {
    const key = switch (request.upgradeRequested()) {
        .websocket => |key| key orelse return error.InvalidUpgrade,
        else => return error.InvalidUpgrade,
    };
    if (request.head.expect != null or (request.head.content_length orelse 0) != 0 or request.head.transfer_encoding != .none)
        return error.InvalidUpgrade;
    if (key.len != 24 or !std.mem.endsWith(u8, key, "==")) return error.InvalidUpgrade;
    var decoded: [16]u8 = undefined;
    std.base64.standard.Decoder.decode(&decoded, key) catch return error.InvalidUpgrade;

    var host: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var connection_upgrade = false;
    var key_count: usize = 0;
    var upgrade_count: usize = 0;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (host != null) return error.InvalidUpgrade;
            host = header.value;
        } else if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            if (origin != null) return error.InvalidOrigin;
            origin = header.value;
        } else if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-version")) {
            if (version != null) return error.InvalidUpgrade;
            version = header.value;
        } else if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-key")) {
            key_count += 1;
        } else if (std.ascii.eqlIgnoreCase(header.name, "upgrade")) {
            upgrade_count += 1;
        } else if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
            var tokens = std.mem.splitScalar(u8, header.value, ',');
            while (tokens.next()) |token| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, token, " \t"), "upgrade")) connection_upgrade = true;
            }
        }
    }
    const authority = host orelse return error.InvalidUpgrade;
    if (authority.len == 0 or key_count != 1 or upgrade_count != 1 or !connection_upgrade or
        !std.mem.eql(u8, version orelse "", "13")) return error.InvalidUpgrade;
    if (origin) |value| {
        if (!originAllowed(authority, value, allowed_origin)) return error.InvalidOrigin;
    }
    return key;
}

fn originAllowed(host: []const u8, origin: []const u8, allowed_origin: ?[]const u8) bool {
    if (allowed_origin) |allowed| {
        if (std.ascii.eqlIgnoreCase(origin, allowed) and std.ascii.eqlIgnoreCase(host, allowed["https://".len..]))
            return true;
    }
    return sameOrigin(host, origin);
}

fn sameOrigin(host: []const u8, origin: []const u8) bool {
    const prefix = "http://";
    if (!std.mem.startsWith(u8, origin, prefix) or !std.ascii.eqlIgnoreCase(host, origin[prefix.len..])) return false;
    // Restrict browser origins to addresses that cannot be rebound in DNS.
    if (std.Io.net.IpAddress.parseLiteral(host)) |_| return true else |_| {}
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.ascii.startsWithIgnoreCase(host, "localhost:")) {
        _ = std.fmt.parseInt(u16, host["localhost:".len..], 10) catch return false;
        return true;
    }
    return false;
}

const Connection = struct {
    io: Io,
    ws: WebSocket,
    reader: *Network.Reader,
    writer: *Network.Writer,
    write_lock: Io.Mutex = .init,
    closing: bool = false,

    fn write(self: *Connection, data: []const u8, opcode: WebSocket.Opcode) !void {
        try self.write_lock.lock(self.io);
        defer self.write_lock.unlock(self.io);
        // After a partial write, no other message may use this socket.
        if (self.closing or self.writer.err != null) return error.WriteFailed;
        if (opcode == .connection_close) self.closing = true;
        self.writer.setTimeout(deadline(self.io));
        try self.ws.writeMessage(data, opcode);
    }

    fn sendFrames(self: *Connection, broadcast: *Broadcast) void {
        var seen: u64 = 0;
        while (true) {
            const frame = broadcast.next(seen) catch return;
            defer broadcast.release(frame);
            self.write(frame.png, .binary) catch return;
            seen = frame.sequence;
        }
    }

    fn receive(self: *Connection) void {
        self.readControl() catch |err| switch (err) {
            error.InvalidFrame => self.write("\x03\xea", .connection_close) catch {},
            error.ApplicationData => self.write("\x03\xeb", .connection_close) catch {},
            else => {},
        };
    }

    fn readControl(self: *Connection) !void {
        const input = self.ws.input;
        while (true) {
            self.reader.setTimeout(.none);
            _ = try input.peekByte(); // An idle viewer need not send anything.
            self.reader.setTimeout(deadline(self.io));
            const header = (try input.takeArray(2)).*;
            if (header[0] & 0x80 == 0 or header[0] & 0x70 != 0 or header[1] & 0x80 == 0)
                return error.InvalidFrame;
            const opcode: WebSocket.Opcode = @fromBackingInt(@intCast(header[0] & 0x0f));
            const len = header[1] & 0x7f;
            switch (opcode) {
                .ping, .pong, .connection_close => if (len > 125) return error.InvalidFrame,
                .text, .binary => return error.ApplicationData,
                else => return error.InvalidFrame,
            }
            const mask = (try input.takeArray(4)).*;
            const payload = try input.take(len);
            if (opcode == .pong) continue;
            for (payload, 0..) |*byte, i| byte.* ^= mask[i % mask.len];
            switch (opcode) {
                .ping => try self.write(payload, .pong),
                .connection_close => {
                    if (len == 1) return error.InvalidFrame;
                    if (len >= 2) {
                        const code = std.mem.readInt(u16, payload[0..2], .big);
                        const valid = switch (code) {
                            1000...1003, 1007...1014, 3000...4999 => true,
                            else => false,
                        };
                        if (!valid or !std.unicode.utf8ValidateSlice(payload[2..])) return error.InvalidFrame;
                    }
                    return self.write(payload, .connection_close);
                },
                else => unreachable,
            }
        }
    }
};

test "browser origins must match a literal address or localhost" {
    try std.testing.expect(sameOrigin("127.0.0.1:8080", "http://127.0.0.1:8080"));
    try std.testing.expect(sameOrigin("[::1]:8080", "http://[::1]:8080"));
    try std.testing.expect(sameOrigin("localhost", "http://localhost"));
    try std.testing.expect(!sameOrigin("127.0.0.1:8080", "http://127.0.0.1:8081"));
    try std.testing.expect(!sameOrigin("127.0.0.1:8080", "null"));
    try std.testing.expect(!sameOrigin("example.org:8080", "http://example.org:8080"));
}

test "an explicitly allowed HTTPS origin must still match Host" {
    const origin = "https://viewer.example.org";
    try std.testing.expect(originAllowed("viewer.example.org", origin, origin));
    try std.testing.expect(!originAllowed("viewer.example.org", origin, null));
    try std.testing.expect(!originAllowed("other.example.org", origin, origin));
    try std.testing.expect(!originAllowed("viewer.example.org", "http://viewer.example.org", origin));
    try std.testing.expect(originAllowed("127.0.0.1:10666", "http://127.0.0.1:10666", origin));
}
