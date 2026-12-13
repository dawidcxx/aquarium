const std = @import("std");
const lib = @import("lib");
const desktop = lib.desktop;
const Bus = lib.AppEventBus;
const river = @import("wayland").client.river;

const Windows = @This();
const Window = struct {
    proxy: *river.WindowV1,
    node: ?*river.NodeV1 = null,
    id: u64,
    title: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    parent: ?*river.WindowV1 = null,
    proposed: ?desktop.Size = null,
    width: i32 = 0,
    height: i32 = 0,
};

gpa: std.mem.Allocator,
io: std.Io,
bus: *Bus,
stack: std.ArrayList(Window) = .empty,
pending: std.ArrayList(*Bus.ActionRequest) = .empty,
last_id: u64 = 0,
seat: ?*river.SeatV1 = null,
output: ?*river.OutputV1 = null,
size: ?desktop.Size = null,
x: i32 = 0,
y: i32 = 0,
interaction: ?*river.WindowV1 = null,
requested_focus: ?u64 = null,
focused: ?u64 = null,
failure: ?error{OutOfMemory} = null,

pub fn deinit(self: *Windows) void {
    for (self.pending.items) |request| request.complete(self.io, error.Canceled);
    self.pending.deinit(self.gpa);
    for (self.stack.items) |window| self.free(window);
    self.stack.deinit(self.gpa);
    if (self.seat) |seat| seat.destroy();
    if (self.output) |output| output.destroy();
}

pub fn addWindow(self: *Windows, proxy: *river.WindowV1) void {
    self.stack.append(self.gpa, .{ .proxy = proxy, .id = self.last_id + 1 }) catch {
        proxy.destroy();
        self.failure = error.OutOfMemory;
        return;
    };
    self.last_id += 1;
    proxy.setListener(*Windows, onWindow, self);
    self.changed();
}

pub fn addSeat(self: *Windows, seat: *river.SeatV1) void {
    if (self.seat != null) {
        seat.destroy();
        return;
    }
    self.seat = seat;
    seat.setListener(*Windows, onSeat, self);
}

pub fn addOutput(self: *Windows, output: *river.OutputV1) void {
    if (self.output != null) {
        output.destroy();
        return;
    }
    self.output = output;
    output.setListener(*Windows, onOutput, self);
}

pub fn snapshot(self: *Windows) Bus.WindowResult {
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const windows = try alloc.alloc(desktop.Window, self.stack.items.len);
    var focused_id: ?[]const u8 = null;
    for (self.stack.items, windows) |window, *item| {
        item.* = .{
            .id = try std.fmt.allocPrint(alloc, "w{d}", .{window.id}),
            .app_id = if (window.app_id) |s| try alloc.dupe(u8, s) else null,
            .title = if (window.title) |s| try alloc.dupe(u8, s) else null,
        };
        if (window.id == self.focused) focused_id = item.id;
    }
    return .{ .arena = arena, .value = .{
        .windows = windows,
        .focused_id = focused_id,
        .last_id = self.last_id,
        .revision = self.bus.windowRevision(),
    } };
}

pub fn enqueue(self: *Windows, manager: *river.WindowManagerV1, request: *Bus.ActionRequest) void {
    if (self.indexOfId(request.payload.id) == null)
        return request.complete(self.io, error.WindowNotFound);
    if (self.pending.items.len >= 32) return request.complete(self.io, error.TooManyRequests);
    self.pending.append(self.gpa, request) catch return request.complete(self.io, error.OutOfMemory);
    manager.manageDirty();
}

pub fn manage(self: *Windows, manager: *river.WindowManagerV1) void {
    if (self.interaction) |proxy| {
        if (self.indexOf(proxy)) |index| self.raise(index);
        self.interaction = null;
    }
    var results: [32]Bus.ActionError!void = undefined;
    for (self.pending.items, results[0..self.pending.items.len]) |request, *result| {
        const index = self.indexOfId(request.payload.id) orelse {
            result.* = error.WindowNotFound;
            continue;
        };
        switch (request.payload.kind) {
            .focus => {
                if (self.seat == null) {
                    result.* = error.InputUnavailable;
                    continue;
                }
                self.raise(index);
            },
            .close => self.stack.items[index].proxy.close(),
        }
        result.* = {};
    }

    for (self.stack.items) |*window| {
        if (window.node == null) window.node = window.proxy.getNode() catch blk: {
            self.failure = error.OutOfMemory;
            break :blk null;
        };
        const size: desktop.Size = if (window.parent == null)
            self.size orelse .{ .width = 0, .height = 0 }
        else
            .{ .width = 0, .height = 0 };
        if (window.proposed == null or !std.meta.eql(window.proposed.?, size)) {
            window.proxy.proposeDimensions(@intCast(size.width), @intCast(size.height));
            window.proposed = size;
        }
    }

    if (self.seat) |seat| {
        const top = if (self.stack.items.len == 0) null else self.stack.items[self.stack.items.len - 1];
        const next = if (top) |window| window.id else null;
        if (self.requested_focus != next) {
            if (top) |window| seat.focusWindow(window.proxy) else seat.clearFocus();
            self.requested_focus = next;
        }
    }
    manager.manageFinish();
    for (self.pending.items, results[0..self.pending.items.len]) |request, result| request.complete(self.io, result);
    self.pending.clearRetainingCapacity();
}

pub fn render(self: *Windows, manager: *river.WindowManagerV1) void {
    for (self.stack.items) |window| {
        const node = window.node orelse continue;
        const size = self.size orelse desktop.Size{ .width = 0, .height = 0 };
        const dx = @max(0, @as(i32, @intCast(size.width)) - window.width);
        const dy = @max(0, @as(i32, @intCast(size.height)) - window.height);
        node.setPosition(self.x + @divTrunc(dx, 2), self.y + @divTrunc(dy, 2));
        node.placeTop();
    }
    manager.renderFinish();
    if (self.focused != self.requested_focus) {
        self.focused = self.requested_focus;
        self.changed();
    }
}

fn raise(self: *Windows, index: usize) void {
    if (index + 1 == self.stack.items.len) return;
    const window = self.stack.orderedRemove(index);
    self.stack.appendAssumeCapacity(window);
    self.changed();
}

fn changed(self: *Windows) void {
    self.bus.windowsChanged(self.io);
}

fn free(self: *Windows, window: Window) void {
    if (window.node) |node| node.destroy();
    window.proxy.destroy();
    if (window.title) |s| self.gpa.free(s);
    if (window.app_id) |s| self.gpa.free(s);
}

fn indexOf(self: *Windows, proxy: *river.WindowV1) ?usize {
    for (self.stack.items, 0..) |window, i| if (window.proxy == proxy) return i;
    return null;
}

fn indexOfId(self: *Windows, id: u64) ?usize {
    for (self.stack.items, 0..) |window, i| if (window.id == id) return i;
    return null;
}

fn setString(self: *Windows, slot: *?[]const u8, str: ?[*:0]const u8) void {
    const next = if (str) |s| self.gpa.dupe(u8, std.mem.span(s)) catch {
        self.failure = error.OutOfMemory;
        return;
    } else null;
    if (slot.*) |old| self.gpa.free(old);
    slot.* = next;
    self.changed();
}

fn onWindow(proxy: *river.WindowV1, event: river.WindowV1.Event, self: *Windows) void {
    const index = self.indexOf(proxy).?;
    const window = &self.stack.items[index];
    switch (event) {
        .closed => {
            const removed = self.stack.orderedRemove(index);
            if (self.focused == removed.id) self.focused = null;
            if (self.requested_focus == removed.id) self.requested_focus = null;
            if (self.interaction == proxy) self.interaction = null;
            for (self.stack.items) |*child| {
                if (child.parent == proxy) child.parent = null;
            }
            self.free(removed);
            self.changed();
        },
        .title => |ev| self.setString(&window.title, ev.title),
        .app_id => |ev| self.setString(&window.app_id, ev.app_id),
        .parent => |ev| window.parent = ev.parent,
        .dimensions => |ev| {
            window.width = ev.width;
            window.height = ev.height;
        },
        else => {},
    }
}

fn onOutput(output: *river.OutputV1, event: river.OutputV1.Event, self: *Windows) void {
    switch (event) {
        .dimensions => |ev| {
            self.size = .{ .width = @intCast(ev.width), .height = @intCast(ev.height) };
        },
        .position => |ev| {
            self.x = ev.x;
            self.y = ev.y;
        },
        .removed => {
            self.output = null;
            self.size = null;
            output.destroy();
        },
        else => {},
    }
}

fn onSeat(seat: *river.SeatV1, event: river.SeatV1.Event, self: *Windows) void {
    switch (event) {
        .removed => {
            seat.destroy();
            self.seat = null;
            self.requested_focus = null;
            self.focused = null;
            self.changed();
        },
        .window_interaction => |ev| self.interaction = ev.window,
        else => {},
    }
}
