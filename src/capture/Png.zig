const std = @import("std");
const Io = std.Io;
const desktop = @import("lib").desktop;

pub fn encode(alloc: std.mem.Allocator, crop: desktop.Rect, rgb: []const u8) ![]u8 {
    var png = Io.Writer.Allocating.init(alloc);
    defer png.deinit();
    const out = &png.writer;
    try out.writeAll("\x89PNG\r\n\x1a\n");
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], crop.width, .big);
    std.mem.writeInt(u32, header[4..8], crop.height, .big);
    header[8..].* = .{ 8, 2, 0, 0, 0 };
    try chunk(out, "IHDR", &header);
    var compressed = try Io.Writer.Allocating.initCapacity(std.heap.smp_allocator, 4096);
    defer compressed.deinit();
    const flate = std.compress.flate;
    var window: [flate.max_window_len]u8 = undefined;
    var compressor = try flate.Compress.init(&compressed.writer, &window, .zlib, .level_1);
    const stride = crop.width * 3;
    for (0..crop.height) |y| {
        try compressor.writer.writeByte(0);
        try compressor.writer.writeAll(rgb[y * stride ..][0..stride]);
    }
    try compressor.finish();
    try chunk(out, "IDAT", compressed.written());
    try chunk(out, "IEND", "");
    return png.toOwnedSlice();
}

fn chunk(out: *Io.Writer, tag: *const [4]u8, data: []const u8) !void {
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(tag);
    try out.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}
