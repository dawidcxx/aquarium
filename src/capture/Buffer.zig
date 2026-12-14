const std = @import("std");
const linux = std.os.linux;
const client = @import("wayland").client;
const wl = client.wl;
const Layout = @FieldType(client.zwlr.ScreencopyFrameV1.Event, "buffer");
const Buffer = @This();

pub const max_bytes = 128 * 1024 * 1024;

layout: Layout,
pixels: []align(std.heap.page_size_min) u8,
proxy: *wl.Buffer,

pub fn init(shm: *wl.Shm, layout: Layout) !Buffer {
    const len = @as(u64, layout.stride) * layout.height;
    if (len == 0 or len > max_bytes or layout.stride < @as(u64, layout.width) * 4)
        return error.InvalidBuffer;

    const fd = try std.posix.memfd_create("aquarium-frame", linux.MFD.CLOEXEC);
    defer _ = linux.close(fd);
    if (linux.errno(linux.ftruncate(fd, @intCast(len))) != .SUCCESS) return error.InvalidBuffer;
    const pixels = try std.posix.mmap(null, @intCast(len), .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    errdefer std.posix.munmap(pixels);
    const pool = try shm.createPool(fd, @intCast(len));
    defer pool.destroy();
    const proxy = try pool.createBuffer(0, @intCast(layout.width), @intCast(layout.height), @intCast(layout.stride), layout.format);
    return .{ .layout = layout, .pixels = pixels, .proxy = proxy };
}

pub fn matches(self: Buffer, layout: Layout) bool {
    return std.meta.eql(self.layout, layout);
}

pub fn deinit(self: Buffer) void {
    self.proxy.destroy();
    std.posix.munmap(self.pixels);
}
