const std = @import("std");
const zio = @import("zio");
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

pub const WaitError = zio.ev.NetPoll.Error || zio.CompletionQueue.SubmitAndWaitError;

/// Wait for readiness in the current Zio task without consuming socket data.
pub fn wait(stream: Io.net.Stream, event: zio.ev.NetPoll.Event, timeout: zio.Timeout) WaitError!void {
    var poll = zio.ev.NetPoll.init(stream.socket.handle, event);
    try zio.CompletionQueue.submitAndWait(&poll.c, timeout);
    try poll.getResult();
}

/// Give a foreign library an owned fd while Zio retains the registered stream.
pub fn duplicateHandle(stream: Io.net.Stream) !Io.net.Socket.Handle {
    const fd = linux.fcntl(stream.socket.handle, linux.F.DUPFD_CLOEXEC, 0);
    return switch (linux.errno(fd)) {
        .SUCCESS => @intCast(fd),
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => |err| posix.unexpectedErrno(err),
    };
}

test "readiness leaves data for the caller and idle waits are cancelable" {
    const runtime = try zio.Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();
    const io = runtime.io();
    var pair: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC,
        0,
        &pair,
    )));
    defer _ = linux.close(pair[1]);
    const stream: Io.net.Stream = .{ .socket = .{ .handle = pair[0], .address = .{ .ip4 = .loopback(0) } } };
    defer stream.close(io);
    try std.testing.expectError(error.Timeout, wait(stream, .recv, .fromMilliseconds(5)));
    var reader = try io.concurrent(wait, .{ stream, .recv, .none });
    try std.testing.expectError(error.Canceled, reader.cancel(io));
    try std.testing.expectEqual(1, linux.write(pair[1], "x", 1));
    try wait(stream, .recv, .none);
    {
        const fd = try duplicateHandle(stream);
        defer _ = linux.close(fd);
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(1, try posix.read(fd, &byte));
        try std.testing.expectEqualStrings("x", &byte);
    }

    try wait(stream, .send, .none);
    const data: [4096]u8 = @splat(0);
    while (true) switch (linux.errno(linux.sendto(pair[0], &data, data.len, linux.MSG.DONTWAIT, null, 0))) {
        .SUCCESS, .INTR => continue,
        .AGAIN => break,
        else => return error.Unexpected,
    };
    var writer = try io.concurrent(wait, .{ stream, .send, .none });
    try std.testing.expectError(error.Canceled, writer.cancel(io));
}
