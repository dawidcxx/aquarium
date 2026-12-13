//! Session-owned history. Entries stay at stable addresses while pipe readers run.
const std = @import("std");
const Programs = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;

mutex: Io.Mutex = .init,
entries: std.ArrayList(*Entry) = .empty,

pub const Summary = struct {
    launch_id: usize,
    program: []const u8,
    pid: ?std.process.Child.Id = null,
    status: enum { starting, running, exited, failed } = .starting,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    failure: ?[]const u8 = null,
};

pub const Stream = enum { stdout, stderr };
pub const limit = 16 * 1024;
const Tail = struct {
    bytes: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    fn append(self: *Tail, gpa: Allocator, data: []const u8) void {
        const chunk = data[data.len -| limit..];
        const drop = (self.bytes.items.len + chunk.len) -| limit;
        if (drop != 0 or chunk.len != data.len) self.truncated = true;
        if (drop != 0) self.bytes.replaceRangeAssumeCapacity(0, drop, &.{});
        self.bytes.appendSlice(gpa, chunk) catch {
            self.truncated = true;
        };
    }
};

pub const Entry = struct {
    summary: Summary,
    tails: [2]Tail = .{ .{}, .{} },
};

pub fn deinit(self: *Programs, gpa: Allocator) void {
    for (self.entries.items) |entry| {
        gpa.free(entry.summary.program);
        for (&entry.tails) |*tail| tail.bytes.deinit(gpa);
        gpa.destroy(entry);
    }
    self.entries.deinit(gpa);
}

pub fn add(self: *Programs, io: Io, gpa: Allocator, program: []const u8) !*Entry {
    const entry = try gpa.create(Entry);
    errdefer gpa.destroy(entry);
    const name = try gpa.dupe(u8, program);
    errdefer gpa.free(name);
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    try self.entries.append(gpa, entry);
    entry.* = .{ .summary = .{ .launch_id = self.entries.items.len, .program = name } };
    return entry;
}

pub fn started(self: *Programs, io: Io, entry: *Entry, pid: std.process.Child.Id) usize {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    entry.summary.pid = pid;
    entry.summary.status = .running;
    return entry.summary.launch_id;
}

pub fn finish(self: *Programs, io: Io, entry: *Entry, result: anyerror!std.process.Child.Term) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const s = &entry.summary;
    s.status = .failed;
    const term = result catch |err| {
        s.failure = @errorName(err);
        return;
    };
    switch (term) {
        .exited => |code| {
            s.exit_code = code;
            if (code == 0) s.status = .exited;
        },
        .signal => |sig| s.signal = @backingInt(sig),
        else => s.failure = @tagName(term),
    }
}

pub fn list(self: *Programs, io: Io, arena: Allocator) ![]Summary {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const results = try arena.alloc(Summary, self.entries.items.len);
    for (results, self.entries.items) |*dest, src| dest.* = src.summary;
    return results;
}

pub fn append(self: *Programs, io: Io, gpa: Allocator, entry: *Entry, stream: Stream, data: []const u8) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    entry.tails[@backingInt(stream)].append(gpa, data);
}

pub const Output = struct { text: []const u8, truncated: bool };

pub fn read(self: *Programs, io: Io, arena: Allocator, id: usize, stream: Stream, max_bytes: usize) !?Output {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (id == 0 or id > self.entries.items.len) return null;
    const tail = self.entries.items[id - 1].tails[@backingInt(stream)];
    const start = tail.bytes.items.len -| max_bytes;
    const text = try arena.dupe(u8, tail.bytes.items[start..]);
    // A byte cutoff or binary output can leave invalid UTF-8 in the JSON reply.
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (n == 0 or i + n > text.len or !std.unicode.utf8ValidateSlice(text[i..][0..n])) {
            text[i] = '?';
            i += 1;
        } else i += n;
    }
    return .{ .text = text, .truncated = tail.truncated or start != 0 };
}
