const std = @import("std");
const zio = @import("zio");
const lib = @import("lib");
const desktop = lib.desktop;
const Bus = lib.AppEventBus;
const Model = @import("Model.zig").Model;
const capture_lib = @import("capture");
const Capture = capture_lib.Capture;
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
    const len = Capture.rgbLen(crop) catch return error.ScreenshotFailed;
    const rgb = try gpa.alloc(u8, len);
    defer gpa.free(rgb);
    capture.grab(crop, rgb, false) catch |err| switch (err) {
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
    const png = capture_lib.Png.encode(arena.allocator(), crop, rgb) catch return error.OutOfMemory;
    return .{ .arena = arena, .value = .{ .width = size.width, .height = size.height, .region = crop, .png = png } };
}
