//! Synchronous sd-bus calls run only on a blocking worker, one snapshot at a time.
const std = @import("std");
const c = @import("sd_bus");
const lib = @import("lib");
const desktop = lib.desktop;
const AtSpi = @This();
const Message = *c.sd_bus_message;
const Ref = struct { name: [:0]const u8, path: [:0]const u8 };
const root: Ref = .{ .name = "org.a11y.atspi.Registry", .path = "/org/a11y/atspi/accessible/root" };
const accessible = "org.a11y.atspi.Accessible";
const action_iface = "org.a11y.atspi.Action";
const Item = struct { ref: Ref, id: []const u8, parent: ?[]const u8 };
const Error = lib.AppEventBus.AccessError;

bus: *c.sd_bus,
alloc: std.mem.Allocator,
deadline: i64,
truncated: bool = false,

fn now() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn connect(address: [:0]const u8) !*c.sd_bus {
    var bus: ?*c.sd_bus = null;
    if (c.sd_bus_new(&bus) < 0) return error.OutOfMemory;
    errdefer _ = c.sd_bus_close_unref(bus);
    if (c.sd_bus_set_address(bus, address.ptr) < 0 or c.sd_bus_set_bus_client(bus, 1) < 0 or
        c.sd_bus_set_method_call_timeout(bus, 300_000) < 0 or c.sd_bus_start(bus) < 0)
        return error.AccessibilityUnavailable;
    return bus.?;
}

pub fn ready(address: [:0]const u8) bool {
    const bus = connect(address) catch return false;
    defer _ = c.sd_bus_close_unref(bus);
    return c.sd_bus_call_method(bus, root.name.ptr, root.path.ptr, accessible, "GetChildren", null, null, "") >= 0;
}

pub fn execute(address: [:0]const u8, command: desktop.Access) lib.AppEventBus.AccessResult {
    const bus = try connect(address);
    defer _ = c.sd_bus_close_unref(bus);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    errdefer arena.deinit();
    var self: AtSpi = .{ .bus = bus, .alloc = arena.allocator(), .deadline = now() + 3000 };
    const nodes = switch (command) {
        .tree => |tree| try self.snapshot(tree.root, tree.max_nodes),
        .action => |a| blk: {
            const ref = try self.parse(a.id);
            _ = try self.callString(ref, "GetRoleName");
            const actions = try self.actionsFor(ref);
            for (actions, 0..) |name, i| {
                if (!std.mem.eql(u8, name, a.action)) continue;
                var msg: ?Message = null;
                if (c.sd_bus_call_method(bus, ref.name.ptr, ref.path.ptr, action_iface, "DoAction", null, &msg, "i", @as(c_int, @intCast(i))) < 0)
                    return error.ActionFailed;
                defer _ = c.sd_bus_message_unref(msg);
                var ok: c_int = 0;
                if (c.sd_bus_message_read(msg, "b", &ok) <= 0 or ok == 0) return error.ActionFailed;
                break :blk &.{};
            }
            return error.ActionUnavailable;
        },
    };
    return .{ .arena = arena, .value = .{ .nodes = nodes, .truncated = self.truncated } };
}

fn parse(self: *AtSpi, id: []const u8) Error!Ref {
    const split = std.mem.indexOfScalar(u8, id, '/') orelse return error.NodeNotFound;
    if (id.len > 1024 or std.mem.indexOfScalar(u8, id, 0) != null or !std.mem.startsWith(u8, id, ":") or
        !std.mem.startsWith(u8, id[split..], "/org/a11y/atspi/accessible/")) return error.NodeNotFound;
    const name = try self.alloc.dupeSentinel(u8, id[0..split], 0);
    const path = try self.alloc.dupeSentinel(u8, id[split..], 0);
    if (c.sd_bus_service_name_is_valid(name.ptr) == 0 or c.sd_bus_object_path_is_valid(path.ptr) == 0) return error.NodeNotFound;
    return .{ .name = name, .path = path };
}

fn call(self: *AtSpi, ref: Ref, iface: [:0]const u8, method: [:0]const u8) Error!Message {
    if (now() >= self.deadline) return error.AccessibilityTimeout;
    var msg: ?Message = null;
    const rc = c.sd_bus_call_method(self.bus, ref.name.ptr, ref.path.ptr, iface.ptr, method.ptr, null, &msg, "");
    if (rc < 0) {
        if (rc == -@as(c_int, @backingInt(std.posix.E.TIMEDOUT))) return error.AccessibilityTimeout;
        return error.NodeNotFound;
    }
    return msg.?;
}

fn string(self: *AtSpi, value: [*:0]const u8) ![]const u8 {
    const bytes = std.mem.span(value);
    var len = @min(bytes.len, 2048);
    if (len < bytes.len) {
        self.truncated = true;
        while (len > 0 and bytes[len] & 0xc0 == 0x80) len -= 1;
    }
    return self.alloc.dupe(u8, bytes[0..len]);
}

fn callString(self: *AtSpi, ref: Ref, method: [:0]const u8) Error![]const u8 {
    const msg = try self.call(ref, accessible, method);
    defer _ = c.sd_bus_message_unref(msg);
    var s: [*:0]const u8 = undefined;
    if (c.sd_bus_message_read(msg, "s", &s) <= 0) return error.NodeNotFound;
    return self.string(s);
}

fn children(self: *AtSpi, ref: Ref, parent: ?[]const u8, queue: *std.ArrayList(Item), limit: usize) Error!void {
    const msg = try self.call(ref, accessible, "GetChildren");
    defer _ = c.sd_bus_message_unref(msg);
    if (c.sd_bus_message_enter_container(msg, 'a', "(so)") <= 0) return error.NodeNotFound;
    var name: [*:0]const u8 = undefined;
    var path: [*:0]const u8 = undefined;
    while (c.sd_bus_message_read(msg, "(so)", &name, &path) > 0) {
        if (queue.items.len == limit) {
            self.truncated = true;
            break;
        }
        const id = try std.mem.concat(self.alloc, u8, &.{ std.mem.span(name), std.mem.span(path) });
        const child = self.parse(id) catch |err| switch (err) {
            error.NodeNotFound => continue,
            else => return err,
        };
        try queue.append(self.alloc, .{ .id = id, .ref = child, .parent = parent });
    }
}

fn snapshot(self: *AtSpi, start: ?[]const u8, limit: usize) Error![]const desktop.Accessible {
    var queue: std.ArrayList(Item) = .empty;
    if (start) |id| {
        try queue.append(self.alloc, .{ .id = try self.alloc.dupe(u8, id), .ref = try self.parse(id), .parent = null });
    } else {
        self.children(root, null, &queue, limit) catch |err| return if (err == error.NodeNotFound) error.AccessibilityUnavailable else err;
    }
    var nodes: std.ArrayList(desktop.Accessible) = .empty;
    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const item = queue.items[index];
        const node = self.inspect(item) catch |err| switch (err) {
            error.NodeNotFound => {
                if (start != null and index == 0) return err;
                self.truncated = true;
                continue;
            },
            else => return err,
        };
        try nodes.append(self.alloc, node);
        self.children(item.ref, item.id, &queue, limit) catch |err| switch (err) {
            error.NodeNotFound => self.truncated = true,
            else => return err,
        };
    }
    return nodes.items;
}

fn inspect(self: *AtSpi, item: Item) Error!desktop.Accessible {
    const ref = item.ref;
    const role = try self.callString(ref, "GetRoleName");
    var node: desktop.Accessible = .{ .id = item.id, .parent = item.parent, .role = role, .name = "" };
    var name: [*c]u8 = null;
    if (c.sd_bus_get_property_string(self.bus, ref.name.ptr, ref.path.ptr, accessible, "Name", null, &name) >= 0) {
        defer std.c.free(name);
        node.name = try self.string(@ptrCast(name));
    }
    node.states = try self.statesFor(ref);
    const interfaces = try self.call(ref, accessible, "GetInterfaces");
    defer _ = c.sd_bus_message_unref(interfaces);
    if (c.sd_bus_message_enter_container(interfaces, 'a', "s") <= 0) return node;
    var interface: [*:0]const u8 = undefined;
    while (c.sd_bus_message_read(interfaces, "s", &interface) > 0) {
        const iface = std.mem.span(interface);
        if (std.mem.eql(u8, iface, action_iface)) {
            node.actions = try self.actionsFor(ref);
        } else if (std.mem.eql(u8, iface, "org.a11y.atspi.Value")) {
            var value: f64 = 0;
            if (c.sd_bus_get_property_trivial(self.bus, ref.name.ptr, ref.path.ptr, interface, "CurrentValue", null, 'd', &value) >= 0 and std.math.isFinite(value))
                node.value = value;
        } else if (std.mem.eql(u8, iface, "org.a11y.atspi.Text") and !std.mem.eql(u8, role, "password text")) {
            var msg: ?Message = null;
            if (c.sd_bus_call_method(self.bus, ref.name.ptr, ref.path.ptr, interface, "GetText", null, &msg, "ii", @as(c_int, 0), @as(c_int, 512)) < 0) continue;
            defer _ = c.sd_bus_message_unref(msg);
            var text: [*:0]const u8 = undefined;
            if (c.sd_bus_message_read(msg, "s", &text) > 0) node.text = try self.string(text);
        }
    }
    return node;
}

fn actionsFor(self: *AtSpi, ref: Ref) Error![]const []const u8 {
    const msg = self.call(ref, action_iface, "GetActions") catch |err| return if (err == error.NodeNotFound) &.{} else err;
    defer _ = c.sd_bus_message_unref(msg);
    var actions: std.ArrayList([]const u8) = .empty;
    if (c.sd_bus_message_enter_container(msg, 'a', "(sss)") <= 0) return &.{};
    var name: [*:0]const u8 = undefined;
    var description: [*:0]const u8 = undefined;
    var binding: [*:0]const u8 = undefined;
    while (actions.items.len < 32 and c.sd_bus_message_read(msg, "(sss)", &name, &description, &binding) > 0) {
        // Chromium can leave every string in GetActions empty even though
        // GetName returns the action. Preserve indices for DoAction.
        if (name[0] == 0) {
            if (now() >= self.deadline) return error.AccessibilityTimeout;
            var single: ?Message = null;
            const index: c_int = @intCast(actions.items.len);
            if (c.sd_bus_call_method(self.bus, ref.name.ptr, ref.path.ptr, action_iface, "GetName", null, &single, "i", index) < 0) break;
            defer _ = c.sd_bus_message_unref(single);
            if (c.sd_bus_message_read(single, "s", &name) <= 0 or name[0] == 0) break;
            try actions.append(self.alloc, try self.string(name));
        } else {
            try actions.append(self.alloc, try self.string(name));
        }
    }
    return actions.items;
}

fn statesFor(self: *AtSpi, ref: Ref) Error![]const []const u8 {
    const msg = try self.call(ref, accessible, "GetState");
    defer _ = c.sd_bus_message_unref(msg);
    if (c.sd_bus_message_enter_container(msg, 'a', "u") <= 0) return &.{};
    var bits: u32 = 0;
    if (c.sd_bus_message_read(msg, "u", &bits) <= 0) return &.{};
    var states: std.ArrayList([]const u8) = .empty;
    // ATSPI_STATE_* indices in the first 32-bit word.
    inline for (.{ .{ 1, "active" }, .{ 4, "checked" }, .{ 7, "editable" }, .{ 8, "enabled" }, .{ 10, "expanded" }, .{ 12, "focused" }, .{ 23, "selected" }, .{ 25, "showing" }, .{ 30, "visible" } }) |state| {
        if (bits & (@as(u32, 1) << state[0]) != 0) try states.append(self.alloc, state[1]);
    }
    return states.items;
}
