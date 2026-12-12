const std = @import("std");

const linux = std.os.linux;

pub const RunSupervisedError = std.process.SpawnError || std.process.Child.WaitError ||
    std.Io.ConcurrentError || std.posix.UnexpectedError;

pub const RunSupervisedOptions = struct {
    argv: []const []const u8,
    environ_map: ?*const std.process.Environ.Map = null,
};

/// Kill the group on cancellation or when its leader exits.
pub fn runSupervised(io: std.Io, options: RunSupervisedOptions) RunSupervisedError!std.process.Child.Term {
    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .pgid = 0,
    });
    return waitGroup(io, &child);
}

fn waitGroup(io: std.Io, child: *std.process.Child) !std.process.Child.Term {
    const result = watchAndStop(io, child.id.?);

    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const term = try child.wait(io);
    try result;
    return term;
}

fn watchAndStop(io: std.Io, pid: std.posix.pid_t) !void {
    var exited: std.Io.Event = .unset;
    var observer = io.concurrent(observeExit, .{ io, pid, &exited }) catch |err| {
        killAsync(pid);
        return err;
    };

    const result = exited.wait(io);
    killAsync(pid);
    try observer.await(io);
    return result;
}

fn killAsync(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => std.log.err("failed to stop process group {d}: {t}", .{ pid, err }),
    };
}

// WNOWAIT keeps the leader's PID reserved until the group has been signaled.
fn observeExit(io: std.Io, pid: std.posix.pid_t, exited: *std.Io.Event) !void {
    defer exited.set(io);
    var info: linux.siginfo_t = undefined;
    const flags = linux.W.EXITED | linux.W.NOWAIT;
    while (true) switch (linux.errno(linux.waitid(.PID, pid, &info, flags, null))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

test "canceling waitGroup terminates and reaps a live child" {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "kill -STOP $$" },
        .pgid = 0,
    });
    const pid = child.id.?;
    var task = io.concurrent(waitGroup, .{ io, &child }) catch |err| {
        killAsync(pid);
        _ = try child.wait(io);
        return err;
    };
    try std.testing.expectError(error.Canceled, task.cancel(io));

    var info: linux.siginfo_t = undefined;
    const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG, null);
    try std.testing.expectEqual(linux.E.CHILD, linux.errno(rc));
}

test "runSupervised preserves the natural exit status" {
    const term = try runSupervised(std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 17" },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 17 }, term);
}
