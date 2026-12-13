const std = @import("std");

pub fn Owned(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            var arena = self.arena;
            arena.deinit();
        }
    };
}

pub const Point = struct {
    x: f64,
    y: f64,

    pub fn valid(self: Point) bool {
        return self.x >= 0 and self.x <= 1 and self.y >= 0 and self.y <= 1;
    }

    pub fn clone(self: Point, _: std.mem.Allocator) std.mem.Allocator.Error!Point {
        return self;
    }

    pub const Result = InputError!void;
};

pub const Window = struct { id: []const u8, app_id: ?[]const u8, title: ?[]const u8 };
pub const Windows = struct {
    windows: []const Window,
    focused_id: ?[]const u8,
    last_id: u64,
    revision: u32,
};

pub fn windowId(id: []const u8) ?u64 {
    if (id.len < 2 or id[0] != 'w' or id[1] == '0') return null;
    for (id[1..]) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseInt(u64, id[1..], 10) catch null;
}

pub const WindowAction = struct {
    id: u64,
    kind: enum { focus, close },

    pub fn clone(self: WindowAction, _: std.mem.Allocator) std.mem.Allocator.Error!WindowAction {
        return self;
    }
};

pub const InputError = error{
    Canceled,
    Closed,
    OutOfMemory,
    InvalidCoordinates,
    InvalidArguments,
    InputUnavailable,
    FocusChanged,
    UnsupportedText,
    UnsupportedKey,
    ClipboardUnavailable,
};
pub const Button = enum { left, middle, right };
pub const Modifier = enum { ctrl, alt, shift, super };
pub const Input = struct {
    if_focused: ?[]const u8 = null,
    gesture: union(enum) {
        click: struct { at: Point, button: Button, count: u8 },
        scroll: struct { at: Point, dx: i32, dy: i32 },
        drag: struct { from: Point, to: Point, button: Button },
        key: struct { key: []const u8, modifiers: []const Modifier },
        text: []const u8,
        clipboard: struct { text: []const u8, paste: bool },
    },

    pub fn clone(self: Input, alloc: std.mem.Allocator) std.mem.Allocator.Error!Input {
        var copy = self;
        if (self.if_focused) |id| copy.if_focused = try alloc.dupe(u8, id);
        switch (copy.gesture) {
            .key => |*key| {
                key.key = try alloc.dupe(u8, key.key);
                key.modifiers = try alloc.dupe(Modifier, key.modifiers);
            },
            .text => |text| copy.gesture = .{ .text = try alloc.dupe(u8, text) },
            .clipboard => |*clip| clip.text = try alloc.dupe(u8, clip.text),
            else => {},
        }
        return copy;
    }

    pub fn valid(self: Input) bool {
        if (self.if_focused) |id| if (id.len == 0) return false;
        return switch (self.gesture) {
            .click => |click| click.at.valid() and click.count >= 1 and click.count <= 3,
            .scroll => |scroll| scroll.at.valid() and (scroll.dx != 0 or scroll.dy != 0) and
                scroll.dx >= -1000 and scroll.dx <= 1000 and scroll.dy >= -1000 and scroll.dy <= 1000,
            .drag => |drag| drag.from.valid() and drag.to.valid(),
            .key => |key| validKey(key.key, key.modifiers),
            .text => |text| text.len > 0 and text.len <= 16384 and std.unicode.utf8ValidateSlice(text),
            .clipboard => |clip| (!clip.paste or clip.text.len != 0) and clip.text.len <= clipboard_limit and
                std.unicode.utf8ValidateSlice(clip.text) and std.mem.indexOfScalar(u8, clip.text, 0) == null,
        };
    }

    fn validKey(key: []const u8, modifiers: []const Modifier) bool {
        if (key.len == 0 or key.len >= 64 or std.mem.indexOfScalar(u8, key, 0) != null) return false;
        var seen: std.EnumSet(Modifier) = .{};
        for (modifiers) |modifier| {
            if (seen.contains(modifier)) return false;
            seen.insert(modifier);
        }
        return true;
    }
};

pub const clipboard_limit = 1024 * 1024;

pub const Accessible = struct {
    id: []const u8,
    parent: ?[]const u8,
    role: []const u8,
    name: []const u8,
    text: ?[]const u8 = null,
    value: ?f64 = null,
    actions: []const []const u8 = &.{},
    states: []const []const u8 = &.{},
};
pub const Tree = struct { nodes: []const Accessible, truncated: bool };
pub const Access = union(enum) {
    tree: struct { root: ?[]const u8 = null, max_nodes: u16 = 256 },
    action: struct { id: []const u8, action: []const u8 },

    pub fn clone(self: Access, alloc: std.mem.Allocator) !Access {
        var copy = self;
        switch (copy) {
            .tree => |*tree| if (tree.root) |id| {
                tree.root = try alloc.dupe(u8, id);
            },
            .action => |*a| {
                a.id = try alloc.dupe(u8, a.id);
                a.action = try alloc.dupe(u8, a.action);
            },
        }
        return copy;
    }
};

pub const Rect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    pub fn fits(self: Rect, width: u32, height: u32) bool {
        return self.width > 0 and self.height > 0 and self.x <= width and self.y <= height and
            self.width <= width - self.x and self.height <= height - self.y;
    }
};

pub const Size = struct { width: u32, height: u32 };
pub const Observation = struct {
    region: ?Rect = null,
    kind: enum { screenshot, ocr, describe },

    pub fn clone(self: Observation, _: std.mem.Allocator) std.mem.Allocator.Error!Observation {
        return self;
    }
};
pub const Node = struct { text: []const u8, bounds: Rect, center: Point, appearance: []const u8 };
pub const Frame = struct { width: u32, height: u32, region: Rect, png: []const u8 = &.{}, nodes: []const Node = &.{} };

test "window ids round trip and reject foreign names" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, 7), windowId("w7"));
    try testing.expectEqual(@as(?u64, 123), windowId("w123"));
    try testing.expectEqual(@as(?u64, null), windowId("7"));
    try testing.expectEqual(@as(?u64, null), windowId("w"));
    try testing.expectEqual(@as(?u64, null), windowId("w0"));
    try testing.expectEqual(@as(?u64, null), windowId("w-1"));
    try testing.expectEqual(@as(?u64, null), windowId("w1x"));
    try testing.expectEqual(@as(?u64, null), windowId(""));
}

test "input validation rejects ambiguous or out-of-range gestures" {
    const testing = std.testing;
    const click = Input{ .gesture = .{ .click = .{ .at = .{ .x = 0.5, .y = 0.5 }, .button = .left, .count = 1 } } };
    try testing.expect(click.valid());
    try testing.expect(!(Input{ .gesture = .{ .click = .{ .at = .{ .x = -0.1, .y = 0.5 }, .button = .left, .count = 1 } } }).valid());
    try testing.expect(!(Input{ .gesture = .{ .click = .{ .at = .{ .x = 0.5, .y = 0.5 }, .button = .left, .count = 0 } } }).valid());
    try testing.expect(!(Input{ .gesture = .{ .scroll = .{ .at = .{ .x = 0.5, .y = 0.5 }, .dx = 0, .dy = 0 } } }).valid());
    try testing.expect(!(Input{ .gesture = .{ .scroll = .{ .at = .{ .x = 0.5, .y = 0.5 }, .dx = 1001, .dy = 0 } } }).valid());
    try testing.expect(!(Input{ .gesture = .{ .text = "" } }).valid());
    try testing.expect(!(Input{ .gesture = .{ .key = .{ .key = "a", .modifiers = &.{ .ctrl, .ctrl } } } }).valid());
    try testing.expect((Input{ .gesture = .{ .key = .{ .key = "a", .modifiers = &.{ .ctrl, .shift } } } }).valid());
}

test "rectangles must fit the output" {
    const testing = std.testing;
    try testing.expect((Rect{ .x = 0, .y = 0, .width = 1280, .height = 720 }).fits(1280, 720));
    try testing.expect(!(Rect{ .x = 1, .y = 0, .width = 1280, .height = 720 }).fits(1280, 720));
    try testing.expect(!(Rect{ .x = 0, .y = 0, .width = 0, .height = 720 }).fits(1280, 720));
}
