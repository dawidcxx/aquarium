const std = @import("std");
const zio = @import("zio");
const lib = @import("lib");
const desktop = lib.desktop;
const Bus = lib.AppEventBus;
const Model = @import("Model.zig").Model;
const Capture = @import("Capture.zig");
const Io = std.Io;

pub const RunError = std.mem.Allocator.Error || Io.Cancelable;

pub fn run(bus: *Bus, io: Io, gpa: std.mem.Allocator, path: []const u8, vulkan: bool) RunError!void {
    defer bus.closeVision(io);
    var capture: Capture = .{ .io = io, .path = path };
    defer capture.deinit();
    var model: Model = .{ .vulkan = vulkan };
    defer model.deinit(std.heap.smp_allocator);
    while (true) {
        const request = bus.receiveObservation(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        request.complete(io, observe(bus, io, gpa, &capture, &model, request.payload));
    }
}

fn observe(bus: *Bus, io: Io, gpa: std.mem.Allocator, capture: *Capture, model: *Model, observation: desktop.Observation) Bus.ObservationResult {
    const size = (try bus.outputSize(io)) orelse return error.CaptureUnavailable;
    const crop = observation.region orelse desktop.Rect{ .x = 0, .y = 0, .width = size.width, .height = size.height };
    if (!crop.fits(size.width, size.height)) return error.InvalidArguments;
    const rgb = try gpa.alloc(u8, @as(usize, crop.width) * crop.height * 3);
    defer gpa.free(rgb);
    capture.grab(crop, rgb) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory, error.CaptureUnavailable => |e| return e,
        else => {
            std.log.warn("screencopy failed: {t}", .{err});
            return error.ScreenshotFailed;
        },
    };
    var worker = zio.spawnBlocking(process, .{ model, rgb, size, crop, observation.kind }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return if (observation.kind == .screenshot) error.ScreenshotFailed else error.InferenceFailed;
    };
    return worker.join();
}

fn process(model: *Model, rgb: []const u8, size: desktop.Size, crop: desktop.Rect, kind: @FieldType(desktop.Observation, "kind")) Bus.ObservationResult {
    if (kind != .screenshot) return model.run(rgb, size, crop, kind == .describe);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    errdefer arena.deinit();
    const png = encode(arena.allocator(), crop, rgb) catch return error.OutOfMemory;
    return .{ .arena = arena, .value = .{ .width = size.width, .height = size.height, .region = crop, .png = png } };
}

fn encode(alloc: std.mem.Allocator, crop: desktop.Rect, rgb: []const u8) ![]const u8 {
    var png = Io.Writer.Allocating.init(alloc);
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
    return png.written();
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
