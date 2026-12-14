//! Lazy Wayland connection. Keep this instance in place once listeners are installed.
const std = @import("std");
const Io = std.Io;
const net = @import("stdx").net;
const desktop = @import("lib").desktop;
const client = @import("wayland").client;
const wl = client.wl;
const Manager = client.zwlr.ScreencopyManagerV1;
const Frame = client.zwlr.ScreencopyFrameV1;
const Buffer = @import("Buffer.zig");
const Capture = @This();

io: Io,
path: []const u8,
stream: ?Io.net.Stream = null,
display: *wl.Display = undefined,
deadline: Io.Timestamp = undefined,
manager: ?*Manager = null,
output: ?*wl.Output = null,
shm: ?*wl.Shm = null,
buffer: ?@FieldType(Frame.Event, "buffer") = null,
storage: ?Buffer = null,
inverted: bool = false,
ready: bool = false,
failed: bool = false,

pub fn deinit(self: *Capture) void {
    const stream = self.stream orelse return;
    if (self.storage) |*storage| storage.deinit();
    inline for (.{ self.manager, self.output, self.shm }) |slot| {
        if (slot) |proxy| wl.Proxy.destroy(@ptrCast(proxy));
    }
    self.display.disconnect();
    stream.close(self.io);
    self.* = .{ .io = self.io, .path = self.path };
}

fn connect(self: *Capture) !void {
    const address = try Io.net.UnixAddress.init(self.path);
    const stream = try address.connect(self.io);
    errdefer stream.close(self.io);
    const display = try wl.Display.connectToFd(try net.duplicateHandle(stream));
    self.display = display;
    self.stream = stream;
}

fn bindGlobals(self: *Capture) !void {
    const display = self.display;
    const registry = try display.getRegistry();
    defer registry.destroy();
    registry.setListener(*Capture, onRegistry, self);
    const sync = try display.sync();
    defer sync.destroy();
    sync.setListener(*Capture, onSync, self);
    while (!self.ready) try self.dispatch();
}

/// Reject crops that cannot fit in a four-byte Wayland pixel buffer before allocating RGB.
pub fn rgbLen(crop: desktop.Rect) error{InvalidBuffer}!usize {
    const pixels = @as(u64, crop.width) * crop.height;
    if (pixels == 0 or pixels > Buffer.max_bytes / 4) return error.InvalidBuffer;
    return @intCast(pixels * 3);
}

pub fn grab(self: *Capture, crop: desktop.Rect, rgb: []u8, overlay_cursor: bool) !void {
    // Abandon outstanding events on timeout, cancellation or protocol failure.
    errdefer self.deinit();
    self.deadline = Io.Clock.awake.now(self.io).addDuration(.fromSeconds(5));
    if (self.stream == null) {
        try self.connect();
        try self.bindGlobals();
    }
    self.buffer = null;
    self.inverted = false;
    self.ready = false;
    const manager = self.manager orelse return error.CaptureUnavailable;
    const output = self.output orelse return error.CaptureUnavailable;
    const shm = self.shm orelse return error.CaptureUnavailable;
    const frame = try manager.captureOutputRegion(@intFromBool(overlay_cursor), output, @intCast(crop.x), @intCast(crop.y), @intCast(crop.width), @intCast(crop.height));
    defer frame.destroy();
    frame.setListener(*Capture, onFrame, self);
    while (self.buffer == null) try self.dispatch();
    const b = self.buffer.?;
    if (b.width != crop.width or b.height != crop.height)
        return error.InvalidBuffer;
    const swap = switch (b.format) {
        .argb8888, .xrgb8888 => true,
        .abgr8888, .xbgr8888 => false,
        else => return error.UnsupportedFormat,
    };
    if (self.storage == null or !self.storage.?.matches(b)) {
        if (self.storage) |*storage| storage.deinit();
        self.storage = null;
        self.storage = try Buffer.init(shm, b);
    }
    const storage = &self.storage.?;
    frame.copy(storage.proxy);
    // Screencopy's ready event marks the end of the copy into this buffer.
    // An interrupted copy is never reused: the error path drops the connection.
    while (!self.ready) try self.dispatch();
    for (0..b.height) |y| {
        const row = if (self.inverted) b.height - 1 - y else y;
        const src = storage.pixels[row * b.stride ..];
        const dst = rgb[y * b.width * 3 ..];
        for (0..b.width) |x| {
            const p = src[x * 4 ..][0..4];
            dst[x * 3 ..][0..3].* = if (swap) .{ p[2], p[1], p[0] } else p[0..3].*;
        }
    }
}

fn dispatch(self: *Capture) !void {
    const io = self.io;
    const timeout: Io.Timeout = .{ .deadline = .{ .clock = .awake, .raw = self.deadline } };
    while (true) {
        if (Io.Clock.awake.now(io).compare(.gte, self.deadline)) return error.Timeout;
        switch (self.display.flush()) {
            .SUCCESS => break,
            .AGAIN => try net.wait(self.stream.?, .send, .fromStd(timeout)),
            else => return error.Disconnected,
        }
    }
    if (self.display.prepareRead()) {
        net.wait(self.stream.?, .recv, .fromStd(timeout)) catch |err| {
            self.display.cancelRead();
            return err;
        };
        if (self.display.readEvents() != .SUCCESS) return error.Disconnected;
    }
    if (self.display.dispatchPending() != .SUCCESS or self.failed) return error.ScreenshotFailed;
}

fn onRegistry(registry: *wl.Registry, event: wl.Registry.Event, self: *Capture) void {
    if (event != .global) return;
    const global = event.global;
    // Version 1 delivers a single SHM buffer description before copy.
    inline for (.{ .{ Manager, &self.manager }, .{ wl.Output, &self.output }, .{ wl.Shm, &self.shm } }) |binding| {
        const T, const slot = binding;
        if (slot.* == null and std.mem.orderZ(u8, T.interface.name, global.interface) == .eq) {
            slot.* = registry.bind(global.name, T, 1) catch {
                self.failed = true;
                return;
            };
        }
    }
}

fn onSync(_: *wl.Callback, _: wl.Callback.Event, self: *Capture) void {
    self.ready = true;
}

fn onFrame(_: *Frame, event: Frame.Event, self: *Capture) void {
    switch (event) {
        .buffer => |b| self.buffer = b,
        .flags => |f| self.inverted = f.flags.y_invert,
        .ready => self.ready = true,
        .failed => self.failed = true,
        else => {},
    }
}
