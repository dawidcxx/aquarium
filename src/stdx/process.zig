const std = @import("std");
const zio = @import("zio");

const linux = std.os.linux;

pub const RunSupervisedError = std.process.SpawnError || std.process.Child.WaitError ||
    zio.ev.PipePoll.Error || zio.CompletionQueue.SubmitAndWaitError || std.posix.UnexpectedError;

pub const RunSupervisedOptions = struct {
    argv: []const []const u8,
    environ_map: ?*const std.process.Environ.Map = null,
    cwd: std.process.Child.Cwd = .inherit,
    stdout: std.process.SpawnOptions.StdIo = .inherit,
    stderr: std.process.SpawnOptions.StdIo = .inherit,
};

/// Run in a Zio task. Cancellation kills the group and reaps its leader
/// before returning error.Canceled. Natural exit also stops the group.
pub fn runSupervised(io: std.Io, options: RunSupervisedOptions) RunSupervisedError!std.process.Child.Term {
    var child = try spawnGroup(io, options);
    return waitGroup(io, &child);
}

/// Start a process group. The caller must pass the returned child to waitGroup.
pub fn spawnGroup(io: std.Io, options: RunSupervisedOptions) std.process.SpawnError!std.process.Child {
    return std.process.spawn(io, .{
        .argv = options.argv,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .cwd = options.cwd,
        .stdout = options.stdout,
        .stderr = options.stderr,
        .pgid = 0,
    });
}

pub fn waitReadable(fd: i32) !void {
    var poll = zio.ev.PipePoll.init(fd, .read);
    try zio.CompletionQueue.submitAndWait(&poll.c, .none);
    try poll.getResult();
}

/// On exit or cancellation, terminate the process group and reap its leader.
pub fn waitGroup(io: std.Io, child: *std.process.Child) RunSupervisedError!std.process.Child.Term {
    const pid = child.id.?;
    const result = observeExit(pid);
    killAsync(pid);

    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const term = try child.wait(io);
    try result;
    return term;
}

fn killAsync(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => std.log.err("failed to stop process group {d}: {t}", .{ pid, err }),
    };
}

// A pidfd becomes readable without reaping the leader, keeping its PGID reserved.
fn observeExit(pid: std.posix.pid_t) !void {
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOMEM => return error.SystemResources,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    const fd: std.posix.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    try waitReadable(fd);
}

test "canceling waitGroup terminates and reaps a live child" {
    const runtime = try zio.Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();
    const io = runtime.io();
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
    const runtime = try zio.Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();
    const term = try runSupervised(runtime.io(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 17" },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 17 }, term);
}
