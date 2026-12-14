//! One cached frame. Writers retain only the frame they are currently sending.
const std = @import("std");
const Io = std.Io;
const Broadcast = @This();

io: Io,
gpa: std.mem.Allocator,
mutex: Io.Mutex = .init,
activity: Io.Condition = .init,
published: Io.Condition = .init,
viewers: usize = 0,
generation: u64 = 0,
sequence: u64 = 0,
latest: ?*Frame = null,

pub const Frame = struct {
    png: []const u8,
    sequence: u64,
    refs: std.atomic.Value(usize) = .init(1),
};

pub fn subscribe(self: *Broadcast) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.viewers += 1;
    if (self.viewers == 1) self.activity.signal(self.io);
}

pub fn unsubscribe(self: *Broadcast) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.viewers -= 1;
    if (self.viewers == 0) {
        self.generation +%= 1;
        if (self.latest) |frame| self.release(frame);
        self.latest = null;
        self.activity.signal(self.io);
    }
}

pub fn waitForViewers(self: *Broadcast) Io.Cancelable!u64 {
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    while (self.viewers == 0) try self.activity.wait(self.io, &self.mutex);
    return self.generation;
}

pub fn waitForIdle(self: *Broadcast, generation: u64) Io.Cancelable!void {
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    // A rapid reconnect must still retire the old producer.
    while (self.generation == generation) try self.activity.wait(self.io, &self.mutex);
}

/// Takes ownership of png, even if its producer has been retired.
pub fn publish(self: *Broadcast, generation: u64, png: []const u8) !void {
    errdefer self.gpa.free(png);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.generation != generation or self.viewers == 0) {
        self.gpa.free(png);
        return;
    }
    const frame = try self.gpa.create(Frame);
    self.sequence += 1;
    frame.* = .{ .png = png, .sequence = self.sequence };
    if (self.latest) |old| self.release(old);
    self.latest = frame;
    self.published.broadcast(self.io);
}

pub fn next(self: *Broadcast, seen: u64) Io.Cancelable!*Frame {
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    while (true) {
        if (self.latest) |frame| {
            if (frame.sequence > seen) {
                _ = frame.refs.fetchAdd(1, .monotonic);
                return frame;
            }
        }
        try self.published.wait(self.io, &self.mutex);
    }
}

pub fn release(self: *Broadcast, frame: *Frame) void {
    if (frame.refs.fetchSub(1, .acq_rel) == 1) {
        self.gpa.free(frame.png);
        self.gpa.destroy(frame);
    }
}

test "viewers share the latest frame and retained frames survive idle" {
    const gpa = std.testing.allocator;
    var broadcast: Broadcast = .{ .gpa = gpa, .io = std.testing.io };
    broadcast.subscribe();
    const generation = try broadcast.waitForViewers();
    try broadcast.publish(generation, try gpa.dupe(u8, "one"));
    const first = try broadcast.next(0);
    defer broadcast.release(first);
    broadcast.subscribe();
    const second = try broadcast.next(0);
    defer broadcast.release(second);
    try std.testing.expect(first == second);
    try broadcast.publish(generation, try gpa.dupe(u8, "two"));
    try std.testing.expectEqualStrings("one", first.png);
    const latest = try broadcast.next(first.sequence);
    defer broadcast.release(latest);
    try std.testing.expectEqualStrings("two", latest.png);
    broadcast.unsubscribe();
    broadcast.unsubscribe();
    try std.testing.expectEqual(null, broadcast.latest);
    broadcast.subscribe();
    try broadcast.waitForIdle(generation);
    try broadcast.publish(generation, try gpa.dupe(u8, "stale"));
    try std.testing.expectEqual(null, broadcast.latest);
    broadcast.unsubscribe();
}
