const std = @import("std");
const net = @import("stdx").net;
const client = @import("wayland").client;
const wl = client.wl;
const Manager = client.river.WindowManagerV1;
const MouseMove = @import("lib").AppEventBus.MouseMove;

pub const WaylandClient = struct {
    gpa: std.mem.Allocator,
    display: *wl.Display,
    registry: *wl.Registry,
    manager: ?*Manager = null,
    pointer_manager: ?*client.zwlr.VirtualPointerManagerV1 = null,
    pointer: ?*client.zwlr.VirtualPointerV1 = null,
    keyboard_manager: ?*client.zwp.VirtualKeyboardManagerV1 = null,
    seat: ?*wl.Seat = null,
    output: ?*wl.Output = null,
    children: std.ArrayList(*wl.Proxy) = .empty,
    ready: bool = false,
    failure: ?Error = null,

    pub const Error = error{ OutOfMemory, WindowManagerUnavailable, WindowManagerFinished, WaylandDisconnected };

    // Listener data points at self, so initialize in place.
    pub fn init(self: *WaylandClient, gpa: std.mem.Allocator, stream: std.Io.net.Stream) !void {
        const display = try wl.Display.connectToFd(try net.duplicateHandle(stream));
        errdefer display.disconnect();
        const registry = try display.getRegistry();
        self.* = .{ .gpa = gpa, .display = display, .registry = registry };
        registry.setListener(*WaylandClient, onRegistry, self);
    }

    pub fn deinit(self: *WaylandClient) void {
        if (self.pointer) |pointer| pointer.destroy();
        for (self.children.items) |proxy| proxy.destroy();
        self.children.deinit(self.gpa);
        inline for (.{ self.manager, self.pointer_manager, self.keyboard_manager, self.seat, self.output }) |proxy| {
            if (proxy) |p| wl.Proxy.destroy(@ptrCast(p));
        }
        self.registry.destroy();
        self.display.disconnect();
    }

    pub fn requestManage(self: *WaylandClient) void {
        self.manager.?.manageDirty();
    }

    /// Queue motion and its frame on the actor-owned connection. Completion
    /// acknowledges submission, not delivery to an application or a new frame.
    pub fn mouseMove(self: *WaylandClient, io: std.Io, position: MouseMove) MouseMove.Result {
        if (!position.valid()) return error.InvalidCoordinates;
        if (self.pointer == null) {
            const manager = self.pointer_manager orelse return error.InputUnavailable;
            const seat = self.seat orelse return error.InputUnavailable;
            const output = self.output orelse return error.InputUnavailable;
            self.pointer = if (wl.Proxy.getVersion(@ptrCast(manager)) >= 2)
                try manager.createVirtualPointerWithOutput(seat, output)
            else
                try manager.createVirtualPointer(seat);
        }
        const pointer = self.pointer.?;
        const time: u32 = @truncate(@as(u64, @intCast(std.Io.Clock.awake.now(io).toMilliseconds())));
        const extent = 1_000_000;
        pointer.motionAbsolute(time, @intFromFloat(position.x * extent), @intFromFloat(position.y * extent), extent, extent);
        pointer.frame();
    }

    /// Only the actor reads the display. Call once after the stream becomes readable.
    pub fn dispatch(self: *WaylandClient) Error!void {
        if (self.display.prepareRead() and self.display.readEvents() != .SUCCESS)
            return error.WaylandDisconnected;
        if (self.display.dispatchPending() != .SUCCESS) return error.WaylandDisconnected;
        if (self.failure) |err| return err;
    }

    /// Returns true if the socket needs to become writable before flushing again.
    pub fn flush(self: *WaylandClient) Error!bool {
        return switch (self.display.flush()) {
            .SUCCESS => false,
            .AGAIN => true,
            else => error.WaylandDisconnected,
        };
    }

    fn onRegistry(registry: *wl.Registry, event: wl.Registry.Event, self: *WaylandClient) void {
        if (event != .global) return;
        const global = event.global;
        inline for (.{
            .{ Manager, &self.manager },
            .{ client.zwlr.VirtualPointerManagerV1, &self.pointer_manager },
            .{ client.zwp.VirtualKeyboardManagerV1, &self.keyboard_manager },
            .{ wl.Seat, &self.seat },
            .{ wl.Output, &self.output },
        }) |binding| {
            const T, const slot = binding;
            if (slot.* == null and std.mem.orderZ(u8, T.interface.name, global.interface) == .eq) {
                const proxy = registry.bind(global.name, T, @min(T.generated_version, global.version)) catch {
                    self.failure = error.OutOfMemory;
                    return;
                };
                slot.* = proxy;
                if (T == Manager) proxy.setListener(*WaylandClient, onManager, self);
                return;
            }
        }
    }

    fn onManager(manager: *Manager, event: Manager.Event, self: *WaylandClient) void {
        switch (event) {
            .unavailable => self.failure = error.WindowManagerUnavailable,
            .finished => self.failure = error.WindowManagerFinished,
            .window => |ev| self.track(ev.id, onWindow),
            .seat => |ev| self.track(ev.id, onSeat),
            .output => |ev| self.track(ev.id, onOutput),
            .manage_start => {
                self.ready = true;
                manager.manageFinish();
            },
            .render_start => manager.renderFinish(),
            else => {},
        }
    }

    fn track(self: *WaylandClient, object: anytype, comptime listener: anytype) void {
        const proxy: *wl.Proxy = @ptrCast(object);
        self.children.append(self.gpa, proxy) catch {
            proxy.destroy();
            self.failure = error.OutOfMemory;
            return;
        };
        object.setListener(*WaylandClient, listener, self);
    }

    fn remove(self: *WaylandClient, object: anytype) void {
        const index = std.mem.indexOfScalar(*wl.Proxy, self.children.items, @ptrCast(object)).?;
        _ = self.children.swapRemove(index);
        object.destroy();
    }

    fn onWindow(window: *client.river.WindowV1, event: client.river.WindowV1.Event, self: *WaylandClient) void {
        if (event == .closed) self.remove(window);
    }

    fn onSeat(seat: *client.river.SeatV1, event: client.river.SeatV1.Event, self: *WaylandClient) void {
        if (event == .removed) self.remove(seat);
    }

    fn onOutput(output: *client.river.OutputV1, event: client.river.OutputV1.Event, self: *WaylandClient) void {
        if (event == .removed) self.remove(output);
    }
};
