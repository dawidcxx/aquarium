//! ScreenParser + PP-OCRv3, ported from the Aquarium demo.
//!
//! The UI detector and OCR models are compiled into the binary and executed
//! through ncnn's C API.

const std = @import("std");

const c = @import("ncnn_c");
const desktop = @import("lib").desktop;

const ui_param = @embedFile("models/ui.param");
const ui_bin = @embedFile("models/ui.bin");
const ocr_det_param = @embedFile("models/ocr_det.param");
const ocr_det_bin = @embedFile("models/ocr_det.bin");
const ocr_rec_param = @embedFile("models/ocr_rec.param");
const ocr_rec_bin = @embedFile("models/ocr_rec.bin");
const ocr_keys = @embedFile("models/ocr_keys.txt");

const ui_input = 1280;
const ocr_input = 960;
const rec_height = 48;
const rec_max_width = 1280;
const yolo_conf = 0.12;
const yolo_iou = 0.40;
const ocr_threshold = 0.30;

extern fn stbi_load_from_memory(
    buffer: [*]const u8,
    len: c_int,
    x: *c_int,
    y: *c_int,
    channels_in_file: *c_int,
    desired_channels: c_int,
) ?[*]u8;
extern fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;

const Image = struct {
    width: usize,
    height: usize,
    pixels: []u8,

    fn deinit(self: *const Image, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
    }
};

const Box = struct {
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,

    fn width(self: Box) f32 {
        return self.x2 - self.x1;
    }

    fn height(self: Box) f32 {
        return self.y2 - self.y1;
    }

    fn area(self: Box) f32 {
        return @max(0, self.width()) * @max(0, self.height());
    }

    fn clamp(self: Box, max_width: f32, max_height: f32) Box {
        return .{
            .x1 = std.math.clamp(self.x1, 0, max_width),
            .y1 = std.math.clamp(self.y1, 0, max_height),
            .x2 = std.math.clamp(self.x2, 0, max_width),
            .y2 = std.math.clamp(self.y2, 0, max_height),
        };
    }

    fn toBounds(self: Box, crop: desktop.Rect) desktop.Rect {
        const x: u32 = @intFromFloat(@floor(self.x1));
        const y: u32 = @intFromFloat(@floor(self.y1));
        const right: u32 = @intFromFloat(@ceil(self.x2));
        const bottom: u32 = @intFromFloat(@ceil(self.y2));
        return .{
            .x = crop.x + x,
            .y = crop.y + y,
            .width = right - x,
            .height = bottom - y,
        };
    }
};

const Detection = struct {
    box: Box,
    class_id: usize,
    score: f32,
};

const TextRegion = struct {
    box: Box,
    text: []u8,
};

const Letterbox = struct {
    mat: c.ncnn_mat_t,
    scale: f32,
    pad_x: f32,
    pad_y: f32,
};

/// Loaded ncnn nets plus the OCR dictionary. Owned by the model service.
pub const Model = struct {
    ui_net: c.ncnn_net_t = null,
    det_net: c.ncnn_net_t = null,
    rec_net: c.ncnn_net_t = null,
    keys: std.ArrayList([]const u8) = .empty,

    fn loadOcr(gpa: std.mem.Allocator) !Model {
        var model: Model = .{};
        errdefer model.deinit(gpa);

        model.det_net = try loadModel(ocr_det_param, ocr_det_bin);
        model.rec_net = try loadModel(ocr_rec_param, ocr_rec_bin);

        var it = std.mem.splitScalar(u8, ocr_keys, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            try model.keys.append(gpa, std.mem.trimEnd(u8, line, "\r"));
        }

        return model;
    }

    pub fn deinit(self: *Model, gpa: std.mem.Allocator) void {
        if (self.ui_net) |net| c.ncnn_net_destroy(net);
        if (self.det_net) |net| c.ncnn_net_destroy(net);
        if (self.rec_net) |net| c.ncnn_net_destroy(net);
        self.keys.deinit(gpa);
        self.* = .{};
    }

    pub fn run(self: *Model, png: []const u8, size: desktop.Size, crop: desktop.Rect, describe: bool) @import("lib").AppEventBus.ObservationResult {
        const scratch = std.heap.smp_allocator;
        // ncnn's bilinear resize samples two neighboring rows and columns.
        // A one-pixel strip cannot contain a recognizable line or control.
        if (crop.width < 2 or crop.height < 2) return .{
            .arena = std.heap.ArenaAllocator.init(scratch),
            .value = .{ .width = size.width, .height = size.height, .region = crop },
        };
        if (self.det_net == null) self.* = loadOcr(scratch) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OcrUnavailable,
        };
        if (describe and self.ui_net == null)
            self.ui_net = loadModel(ui_param, ui_bin) catch return error.VisionUnavailable;

        const image = decodePng(scratch, png) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ScreenshotFailed,
        };
        defer image.deinit(scratch);
        if (image.width != crop.width or image.height != crop.height) return error.ScreenshotFailed;

        const detections = if (describe) detectUi(self, scratch, &image) catch |err| return inferenceError(err) else &.{};
        defer if (describe) scratch.free(detections);
        const regions = readText(self, scratch, &image) catch |err| return inferenceError(err);
        defer {
            for (regions) |region| scratch.free(region.text);
            scratch.free(regions);
        }

        var arena = std.heap.ArenaAllocator.init(scratch);
        errdefer arena.deinit();
        const nodes = try merge(arena.allocator(), size, crop, detections, regions);
        return .{ .arena = arena, .value = .{ .width = size.width, .height = size.height, .region = crop, .nodes = nodes } };
    }
};

fn inferenceError(err: anyerror) error{ OutOfMemory, InferenceFailed } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InferenceFailed;
}

fn decodePng(gpa: std.mem.Allocator, bytes: []const u8) !Image {
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    const ptr = stbi_load_from_memory(
        bytes.ptr,
        @intCast(bytes.len),
        &width,
        &height,
        &channels,
        3,
    ) orelse return error.DecodeFailed;
    defer stbi_image_free(@ptrCast(ptr));

    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const pixels = try gpa.dupe(u8, ptr[0 .. w * h * 3]);
    return .{ .width = w, .height = h, .pixels = pixels };
}

fn loadModel(param: [:0]const u8, bin: []const u8) !c.ncnn_net_t {
    const net = c.ncnn_net_create() orelse return error.ModelLoadFailed;
    errdefer c.ncnn_net_destroy(net);
    const opt = c.ncnn_net_get_option(net) orelse return error.ModelLoadFailed;

    c.ncnn_option_set_num_threads(opt, 4);
    c.ncnn_option_set_use_vulkan_compute(opt, 0);
    if (c.ncnn_net_load_param_memory(net, param.ptr) != 0) return error.ModelLoadFailed;

    // Memory model loading returns the number of bytes consumed.
    if (c.ncnn_net_load_model_memory(net, bin.ptr) != bin.len) return error.ModelLoadFailed;
    return net;
}

fn letterbox(image: *const Image, size: usize, mean: f32, norm: f32) !Letterbox {
    const old_w: f32 = @floatFromInt(image.width);
    const old_h: f32 = @floatFromInt(image.height);
    const target: f32 = @floatFromInt(size);
    const scale = @min(target / old_w, target / old_h);
    const new_w: usize = @intFromFloat(@max(1, @round(old_w * scale)));
    const new_h: usize = @intFromFloat(@max(1, @round(old_h * scale)));
    const pad_x: usize = (size - new_w) / 2;
    const pad_y: usize = (size - new_h) / 2;

    const resized = c.ncnn_mat_from_pixels_resize(
        image.pixels.ptr,
        c.NCNN_MAT_PIXEL_RGB,
        @intCast(image.width),
        @intCast(image.height),
        @intCast(image.width * 3),
        @intCast(new_w),
        @intCast(new_h),
        null,
    ) orelse return error.InferenceFailed;
    defer c.ncnn_mat_destroy(resized);

    const dst = c.ncnn_mat_create_3d(@intCast(size), @intCast(size), 3, null) orelse
        return error.InferenceFailed;
    c.ncnn_mat_fill_float(dst, 114.0);

    const src_data: [*]f32 = @ptrCast(@alignCast(c.ncnn_mat_get_data(resized).?));
    const dst_data: [*]f32 = @ptrCast(@alignCast(c.ncnn_mat_get_data(dst).?));
    const src_cstep = c.ncnn_mat_get_cstep(resized);
    const dst_cstep = c.ncnn_mat_get_cstep(dst);

    for (0..3) |ch| {
        for (0..new_h) |y| {
            const src_off = ch * src_cstep + y * new_w;
            const dst_off = ch * dst_cstep + (pad_y + y) * size + pad_x;
            @memcpy(dst_data[dst_off..][0..new_w], src_data[src_off..][0..new_w]);
        }
    }

    const mean_vals = [3]f32{ mean, mean, mean };
    const norm_vals = [3]f32{ norm, norm, norm };
    c.ncnn_mat_substract_mean_normalize(dst, &mean_vals, &norm_vals);

    return .{
        .mat = dst,
        .scale = scale,
        .pad_x = @floatFromInt(pad_x),
        .pad_y = @floatFromInt(pad_y),
    };
}

fn detectUi(self: *Model, gpa: std.mem.Allocator, image: *const Image) ![]Detection {
    const net = self.ui_net orelse return error.ModelNotReady;
    const ex = c.ncnn_extractor_create(net) orelse return error.InferenceFailed;
    defer c.ncnn_extractor_destroy(ex);

    const padded = try letterbox(image, ui_input, 0, 1.0 / 255.0);
    defer c.ncnn_mat_destroy(padded.mat);

    if (c.ncnn_extractor_input(ex, "in0", padded.mat) != 0) return error.InferenceFailed;

    var out: c.ncnn_mat_t = null;
    if (c.ncnn_extractor_extract(ex, "out0", &out) != 0) return error.InferenceFailed;
    defer c.ncnn_mat_destroy(out);

    const w: usize = @intCast(c.ncnn_mat_get_w(out));
    const h: usize = @intCast(c.ncnn_mat_get_h(out));
    if (h < 5) return error.InferenceFailed;

    const data: [*]const f32 = @ptrCast(@alignCast(c.ncnn_mat_get_data(out).?));
    const class_count = h - 4;

    var candidates: std.ArrayList(Detection) = .empty;
    defer candidates.deinit(gpa);

    const orig_w: f32 = @floatFromInt(image.width);
    const orig_h: f32 = @floatFromInt(image.height);

    for (0..w) |i| {
        const cx = data[i];
        const cy = data[w + i];
        const bw = data[2 * w + i];
        const bh = data[3 * w + i];

        var best_class: usize = 0;
        var best_score: f32 = -1;
        for (0..class_count) |k| {
            const score = data[(4 + k) * w + i];
            if (score > best_score) {
                best_score = score;
                best_class = k;
            }
        }
        if (best_score < yolo_conf) continue;

        const box = (Box{
            .x1 = (cx - bw / 2 - padded.pad_x) / padded.scale,
            .y1 = (cy - bh / 2 - padded.pad_y) / padded.scale,
            .x2 = (cx + bw / 2 - padded.pad_x) / padded.scale,
            .y2 = (cy + bh / 2 - padded.pad_y) / padded.scale,
        }).clamp(orig_w, orig_h);

        if (box.area() < 16) continue;
        try candidates.append(gpa, .{
            .box = box,
            .class_id = best_class,
            .score = best_score,
        });
    }

    return nms(gpa, candidates.items);
}

fn nms(gpa: std.mem.Allocator, candidates: []const Detection) ![]Detection {
    if (candidates.len == 0) return gpa.alloc(Detection, 0);

    const order = try gpa.alloc(usize, candidates.len);
    defer gpa.free(order);
    for (order, 0..) |*slot, i| slot.* = i;

    std.mem.sort(usize, order, candidates, struct {
        fn lessThan(items: []const Detection, a: usize, b: usize) bool {
            return items[a].score > items[b].score;
        }
    }.lessThan);

    const suppressed = try gpa.alloc(bool, candidates.len);
    defer gpa.free(suppressed);
    @memset(suppressed, false);

    var kept: std.ArrayList(Detection) = .empty;
    errdefer kept.deinit(gpa);

    for (order) |idx| {
        if (suppressed[idx]) continue;
        const candidate = candidates[idx];
        try kept.append(gpa, candidate);

        for (order) |other_idx| {
            if (other_idx == idx or suppressed[other_idx]) continue;
            if (iou(candidate.box, candidates[other_idx].box) >= yolo_iou) {
                suppressed[other_idx] = true;
            }
        }
    }

    return kept.toOwnedSlice(gpa);
}

fn iou(a: Box, b: Box) f32 {
    const x1 = @max(a.x1, b.x1);
    const y1 = @max(a.y1, b.y1);
    const x2 = @min(a.x2, b.x2);
    const y2 = @min(a.y2, b.y2);
    const inter = @max(0, x2 - x1) * @max(0, y2 - y1);
    const union_area = a.area() + b.area() - inter;
    if (union_area <= 0) return 0;
    return inter / union_area;
}

fn readText(self: *Model, gpa: std.mem.Allocator, image: *const Image) ![]TextRegion {
    const net = self.det_net orelse return error.ModelNotReady;
    const ex = c.ncnn_extractor_create(net) orelse return error.InferenceFailed;
    defer c.ncnn_extractor_destroy(ex);

    const padded = try letterbox(image, ocr_input, 0, 1.0 / 255.0);
    defer c.ncnn_mat_destroy(padded.mat);

    if (c.ncnn_extractor_input(ex, "input", padded.mat) != 0) return error.InferenceFailed;

    var out: c.ncnn_mat_t = null;
    if (c.ncnn_extractor_extract(ex, "output", &out) != 0) return error.InferenceFailed;
    defer c.ncnn_mat_destroy(out);

    const w: usize = @intCast(c.ncnn_mat_get_w(out));
    const h: usize = @intCast(c.ncnn_mat_get_h(out));
    if (w == 0 or h == 0) return gpa.alloc(TextRegion, 0);

    const data: [*]const f32 = @ptrCast(@alignCast(c.ncnn_mat_get_data(out).?));
    const visited = try gpa.alloc(bool, w * h);
    defer gpa.free(visited);
    @memset(visited, false);

    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(gpa);

    var regions: std.ArrayList(TextRegion) = .empty;
    errdefer {
        for (regions.items) |region| gpa.free(region.text);
        regions.deinit(gpa);
    }

    const orig_w: f32 = @floatFromInt(image.width);
    const orig_h: f32 = @floatFromInt(image.height);

    for (0..h) |y| {
        for (0..w) |x| {
            const idx = y * w + x;
            if (visited[idx] or data[idx] < ocr_threshold) continue;

            visited[idx] = true;
            stack.clearRetainingCapacity();
            try stack.append(gpa, idx);

            var min_x: usize = x;
            var max_x: usize = x;
            var min_y: usize = y;
            var max_y: usize = y;
            var count: usize = 0;

            while (stack.pop()) |current| {
                count += 1;
                const cy = current / w;
                const cx = current % w;
                min_x = @min(min_x, cx);
                max_x = @max(max_x, cx);
                min_y = @min(min_y, cy);
                max_y = @max(max_y, cy);

                const neighbors = [_]usize{ current -% 1, current +% 1, current -% w, current +% w };
                for (neighbors, 0..) |neighbor, n| {
                    if (n == 0 and cx == 0) continue;
                    if (n == 1 and cx + 1 >= w) continue;
                    if (n >= 2 and (neighbor >= w * h)) continue;
                    if (visited[neighbor] or data[neighbor] < ocr_threshold) continue;
                    visited[neighbor] = true;
                    try stack.append(gpa, neighbor);
                }
            }

            if (count < 8 or max_x - min_x < 1 or max_y - min_y < 1) continue;

            // DB predicts a text region shrunk toward the glyph centers.
            // Recover the full text box before cropping.
            // Pad in detector pixels before converting back to crop pixels.
            const band_h: f32 = @floatFromInt(max_y - min_y + 1);
            const pad_x: f32 = @max(2, band_h * 0.3);
            const pad_y: f32 = @max(2, band_h * 0.55);
            const box = (Box{
                .x1 = (@as(f32, @floatFromInt(min_x)) - pad_x - padded.pad_x) / padded.scale,
                .y1 = (@as(f32, @floatFromInt(min_y)) - pad_y - padded.pad_y) / padded.scale,
                .x2 = (@as(f32, @floatFromInt(max_x + 1)) + pad_x - padded.pad_x) / padded.scale,
                .y2 = (@as(f32, @floatFromInt(max_y + 1)) + pad_y - padded.pad_y) / padded.scale,
            }).clamp(orig_w, orig_h);

            if (box.area() < 16) continue;

            const words = try splitWords(gpa, image, box);
            defer gpa.free(words);

            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (words) |word| {
                const piece = try recognize(self, gpa, image, word);
                defer gpa.free(piece);
                if (piece.len == 0) continue;
                if (text.items.len != 0) try text.append(gpa, ' ');
                try text.appendSlice(gpa, piece);
            }

            const trimmed = std.mem.trim(u8, text.items, " \t\r\n");
            if (trimmed.len == 0) continue;
            const owned = try gpa.dupe(u8, trimmed);
            errdefer gpa.free(owned);
            try regions.append(gpa, .{ .box = box, .text = owned });
        }
    }

    return regions.toOwnedSlice(gpa);
}

/// Split a detected line into word boxes using the blank columns between
/// glyphs. A gap must exceed a fraction of the text height so that normal
/// letter spacing isn't mistaken for a word boundary.
fn splitWords(gpa: std.mem.Allocator, image: *const Image, box: Box) ![]Box {
    const x0: usize = @intFromFloat(@max(0, @floor(box.x1)));
    const x1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(image.width)), @ceil(box.x2)));
    const y0: usize = @intFromFloat(@max(0, @floor(box.y1)));
    const y1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(image.height)), @ceil(box.y2)));

    var words: std.ArrayList(Box) = .empty;
    errdefer words.deinit(gpa);
    if (x1 <= x0 or y1 <= y0) return words.toOwnedSlice(gpa);

    const height = y1 - y0;
    const pad_x = @max(2, height / 8);
    const pad_y = @max(2, height / 5);

    // Letter spacing varies with the font, so derive the word gap from the
    // observed blank runs instead of using a fixed fraction of the height.
    var runs: std.ArrayList(usize) = .empty;
    defer runs.deinit(gpa);
    var seen_ink = false;
    var run: usize = 0;
    for (x0..x1) |x| {
        if (columnHasInk(image, x, y0, y1)) {
            if (seen_ink and run != 0) try runs.append(gpa, run);
            run = 0;
            seen_ink = true;
        } else if (seen_ink) {
            run += 1;
        }
    }

    var min_gap: usize = @max(4, height / 4);
    if (runs.items.len >= 3) {
        std.mem.sort(usize, runs.items, {}, std.sort.asc(usize));
        min_gap = @max(4, runs.items[runs.items.len / 2] * 2);
    }

    var start: ?usize = null;
    var last_ink: usize = 0;
    var blank: usize = 0;
    for (x0..x1) |x| {
        if (columnHasInk(image, x, y0, y1)) {
            if (start == null) start = x;
            last_ink = x;
            blank = 0;
        } else if (start != null) {
            blank += 1;
            if (blank >= min_gap) {
                try words.append(gpa, (Box{
                    .x1 = @floatFromInt(start.? -| pad_x),
                    .y1 = @floatFromInt(y0 -| pad_y),
                    .x2 = @floatFromInt(@min(image.width, last_ink + 1 + pad_x)),
                    .y2 = @floatFromInt(@min(image.height, y1 + pad_y)),
                }).clamp(@floatFromInt(image.width), @floatFromInt(image.height)));
                start = null;
                blank = 0;
            }
        }
    }
    if (start) |first| {
        try words.append(gpa, (Box{
            .x1 = @floatFromInt(first -| pad_x),
            .y1 = @floatFromInt(y0 -| pad_y),
            .x2 = @floatFromInt(@min(image.width, last_ink + 1 + pad_x)),
            .y2 = @floatFromInt(@min(image.height, y1 + pad_y)),
        }).clamp(@floatFromInt(image.width), @floatFromInt(image.height)));
    }
    if (words.items.len == 0) try words.append(gpa, box);
    return words.toOwnedSlice(gpa);
}

fn columnHasInk(image: *const Image, x: usize, y0: usize, y1: usize) bool {
    var low: u8 = 255;
    var high: u8 = 0;
    for (y0..y1) |y| {
        const rgb = image.pixels[(y * image.width + x) * 3 ..][0..3];
        const brightness: u8 = @intCast((@as(u16, rgb[0]) + rgb[1] + rgb[2]) / 3);
        low = @min(low, brightness);
        high = @max(high, brightness);
    }
    return high - low >= 26;
}

fn recognize(self: *Model, gpa: std.mem.Allocator, image: *const Image, box: Box) ![]u8 {
    const x: usize = @intFromFloat(@max(0, @floor(box.x1)));
    const y: usize = @intFromFloat(@max(0, @floor(box.y1)));
    const right: usize = @intFromFloat(@ceil(box.x2));
    const bottom: usize = @intFromFloat(@ceil(box.y2));

    if (x >= image.width or y >= image.height) return gpa.alloc(u8, 0);
    const crop_w = @min(right, image.width) - x;
    const crop_h = @min(bottom, image.height) - y;
    if (crop_w < 2 or crop_h < 2) return gpa.alloc(u8, 0);

    const target_w: usize = @intFromFloat(std.math.clamp(
        @as(f32, @floatFromInt(crop_w)) * rec_height / @as(f32, @floatFromInt(crop_h)),
        8,
        rec_max_width,
    ));

    const offset = (y * image.width + x) * 3;
    const mat = c.ncnn_mat_from_pixels_resize(
        image.pixels.ptr + offset,
        c.NCNN_MAT_PIXEL_RGB,
        @intCast(crop_w),
        @intCast(crop_h),
        @intCast(image.width * 3),
        @intCast(target_w),
        rec_height,
        null,
    ) orelse return error.InferenceFailed;
    defer c.ncnn_mat_destroy(mat);

    const mean_vals = [3]f32{ 127.5, 127.5, 127.5 };
    const norm_vals = [3]f32{ 1.0 / 127.5, 1.0 / 127.5, 1.0 / 127.5 };
    c.ncnn_mat_substract_mean_normalize(mat, &mean_vals, &norm_vals);

    const net = self.rec_net orelse return error.ModelNotReady;
    const ex = c.ncnn_extractor_create(net) orelse return error.InferenceFailed;
    defer c.ncnn_extractor_destroy(ex);

    if (c.ncnn_extractor_input(ex, "input", mat) != 0) return error.InferenceFailed;

    var out: c.ncnn_mat_t = null;
    if (c.ncnn_extractor_extract(ex, "out", &out) != 0) return error.InferenceFailed;
    defer c.ncnn_mat_destroy(out);

    const out_w: usize = @intCast(c.ncnn_mat_get_w(out));
    const out_h: usize = @intCast(c.ncnn_mat_get_h(out));
    const data: [*]const f32 = @ptrCast(@alignCast(c.ncnn_mat_get_data(out).?));
    const key_list = self.keys;

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);

    var previous: usize = 0;
    for (0..out_h) |t| {
        var best_index: usize = 0;
        var best_score: f32 = -1;
        for (0..out_w) |k| {
            const score = data[t * out_w + k];
            if (score > best_score) {
                best_score = score;
                best_index = k;
            }
        }
        // A CTC blank separates repeated letters, e.g. the two l's in "scroll".
        if (best_index != 0 and best_index != previous)
            try text.appendSlice(gpa, decodeChar(key_list, best_index));
        previous = best_index;
    }

    const trimmed = std.mem.trim(u8, text.items, " \t\r\n");
    if (trimmed.len == 0) {
        text.deinit(gpa);
        return gpa.alloc(u8, 0);
    }

    const result = try gpa.dupe(u8, trimmed);
    text.deinit(gpa);
    return result;
}

fn decodeChar(keys: std.ArrayList([]const u8), index: usize) []const u8 {
    if (index >= 1 and index <= keys.items.len) return keys.items[index - 1];
    // PP-OCR appends a space class after the dictionary entries.
    if (index == keys.items.len + 1) return " ";
    return "";
}

fn merge(
    gpa: std.mem.Allocator,
    size: desktop.Size,
    crop: desktop.Rect,
    detections: []const Detection,
    regions: []const TextRegion,
) ![]desktop.Node {
    var nodes: std.ArrayList(desktop.Node) = .empty;

    const used = try gpa.alloc(bool, detections.len);
    @memset(used, false);

    for (regions) |region| {
        var best: ?usize = null;
        var best_overlap: f32 = 0;
        for (detections, 0..) |detection, i| {
            const overlap = intersection(region.box, detection.box) / @max(1, region.box.area());
            if (overlap > best_overlap) {
                best_overlap = overlap;
                best = i;
            }
        }

        var appearance: []const u8 = "text";
        if (best) |i| {
            if (best_overlap >= 0.5) {
                used[i] = true;
                appearance = appearanceFor(detections[i].class_id);
            }
        }

        try nodes.append(gpa, nodeFor(try gpa.dupe(u8, region.text), appearance, region.box.toBounds(crop), size));
    }

    for (detections, 0..) |detection, i| {
        if (used[i]) continue;
        const class_name = className(detection.class_id);
        if (std.mem.eql(u8, class_name, "Screen")) continue;
        try nodes.append(gpa, nodeFor("", appearanceFor(detection.class_id), detection.box.toBounds(crop), size));
    }

    std.mem.sort(desktop.Node, nodes.items, {}, struct {
        fn lessThan(_: void, a: desktop.Node, b: desktop.Node) bool {
            if (a.bounds.y != b.bounds.y) return a.bounds.y < b.bounds.y;
            return a.bounds.x < b.bounds.x;
        }
    }.lessThan);

    return nodes.items;
}

fn nodeFor(text: []const u8, appearance: []const u8, bounds: desktop.Rect, size: desktop.Size) desktop.Node {
    const x: f64 = @floatFromInt(bounds.x);
    const y: f64 = @floatFromInt(bounds.y);
    const w: f64 = @floatFromInt(bounds.width);
    const h: f64 = @floatFromInt(bounds.height);
    return .{
        .text = text,
        .appearance = appearance,
        .bounds = bounds,
        .center = .{ .x = (x + w / 2) / @as(f64, @floatFromInt(size.width)), .y = (y + h / 2) / @as(f64, @floatFromInt(size.height)) },
    };
}

fn intersection(a: Box, b: Box) f32 {
    const x1 = @max(a.x1, b.x1);
    const y1 = @max(a.y1, b.y1);
    const x2 = @min(a.x2, b.x2);
    const y2 = @min(a.y2, b.y2);
    return @max(0, x2 - x1) * @max(0, y2 - y1);
}

fn className(id: usize) []const u8 {
    const names = [_][]const u8{
        "Table",      "Column/Browser", "Button",       "Utility Button",
        "App Icon",   "Navigation Bar", "Status Bar",   "Search Field",
        "Toolbar",    "Tooltip",        "Video",        "Tab Bar",
        "Side Bar",   "Slider",         "Picker",       "ContextMenu",
        "DockMenu",   "EditMenu",       "Image",        "Scroll",
        "Switch",     "File Icon",      "Chart",        "Window",
        "Screen",     "List",           "List Item",    "PopUp Menu",
        "Steppers",   "Toggles",        "Text Input",   "Rating Indicator",
        "Checkbox",   "Radiobox",       "Select",       "Avatar",
        "Badge",      "Alert",          "Progress bar", "Bottom navigation",
        "Breadcrumb", "Page control",   "Link",         "Menu",
        "Pagination", "Tab",            "Search Bar",   "Date-Time picker",
        "Calendar",   "Text",           "Heading",      "Code snippet",
        "Carousel",   "Notification",   "Logo",
    };
    if (id >= names.len) return "Unknown";
    return names[id];
}

fn appearanceFor(id: usize) []const u8 {
    const name = className(id);
    const mapping = .{
        .{ "Button", "button" },
        .{ "Utility Button", "button" },
        .{ "Link", "text" },
        .{ "Search Field", "input" },
        .{ "Search Bar", "input" },
        .{ "Text Input", "input" },
        .{ "Checkbox", "input" },
        .{ "Radiobox", "input" },
        .{ "Switch", "input" },
        .{ "Toggles", "input" },
        .{ "Slider", "input" },
        .{ "Select", "input" },
        .{ "Picker", "input" },
        .{ "Steppers", "input" },
        .{ "Rating Indicator", "input" },
        .{ "Text", "text" },
        .{ "Heading", "text" },
        .{ "Code snippet", "text" },
        .{ "Image", "image" },
        .{ "App Icon", "icon" },
        .{ "File Icon", "icon" },
        .{ "Logo", "icon" },
        .{ "Avatar", "icon" },
        .{ "Chart", "image" },
        .{ "Menu", "menu" },
        .{ "ContextMenu", "menu" },
        .{ "PopUp Menu", "menu" },
        .{ "DockMenu", "menu" },
        .{ "EditMenu", "menu" },
        .{ "Navigation Bar", "navigation" },
        .{ "Bottom navigation", "navigation" },
        .{ "Tab", "navigation" },
        .{ "Tab Bar", "navigation" },
        .{ "Breadcrumb", "navigation" },
        .{ "Pagination", "navigation" },
        .{ "Side Bar", "sidebar" },
    };

    inline for (mapping) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return "other";
}
