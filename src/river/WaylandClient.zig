const std = @import("std");
const net = @import("stdx").net;
const client = @import("wayland").client;
const wl = client.wl;
const Manager = client.river.WindowManagerV1;
const MouseMove = @import("lib").AppEventBus.MouseMove;
const lib = @import("lib");
const desktop = lib.desktop;
const Windows = @import("Windows.zig");
const Keyboard = @import("Keyboard.zig");
const Clipboard = @import("Clipboard.zig");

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
    keyboard: ?Keyboard = null,
    clipboard: Clipboard,
    windows: Windows,
    managed: bool = false,
    failure: ?Error = null,

    pub const Error = error{ OutOfMemory, WindowManagerUnavailable, WindowManagerFinished, WaylandDisconnected };

    // Listener data points at self, so initialize in place.
    pub fn init(self: *WaylandClient, io: std.Io, gpa: std.mem.Allocator, stream: std.Io.net.Stream, bus: *lib.AppEventBus) !void {
        const display = try wl.Display.connectToFd(try net.duplicateHandle(stream));
        errdefer display.disconnect();
        const registry = try display.getRegistry();
        self.* = .{
            .gpa = gpa,
            .display = display,
            .registry = registry,
            .clipboard = .{ .io = io, .gpa = gpa },
            .windows = .{ .io = io, .gpa = gpa, .bus = bus },
        };
        registry.setListener(*WaylandClient, onRegistry, self);
    }

    pub fn deinit(self: *WaylandClient) void {
        self.clipboard.deinit();
        if (self.pointer) |pointer| pointer.destroy();
        if (self.keyboard) |keyboard| keyboard.deinit();
        self.windows.deinit();
        inline for (.{ self.manager, self.pointer_manager, self.keyboard_manager, self.seat, self.output }) |proxy| {
            if (proxy) |p| wl.Proxy.destroy(@ptrCast(p));
        }
        self.registry.destroy();
        self.display.disconnect();
    }

    /// Queue motion and its frame on the actor-owned connection. Completion
    /// acknowledges submission, not delivery to an application or a new frame.
    pub fn mouseMove(self: *WaylandClient, io: std.Io, position: MouseMove) MouseMove.Result {
        move(self.pointer orelse return error.InputUnavailable, now(io), position);
    }

    pub fn setupInput(self: *WaylandClient, io: std.Io) (std.Io.Cancelable || std.mem.Allocator.Error)!void {
        const seat = self.seat orelse return;
        try self.clipboard.setup(seat);
        if (self.keyboard_manager) |manager| {
            self.keyboard = Keyboard.init(io, manager, seat) catch |err| switch (err) {
                error.InputUnavailable => blk: {
                    std.log.warn("virtual keyboard setup failed", .{});
                    break :blk null;
                },
                else => |e| return e,
            };
        }
        if (self.pointer_manager) |manager| {
            const output = self.output orelse return;
            self.pointer = if (wl.Proxy.getVersion(@ptrCast(manager)) >= 2)
                try manager.createVirtualPointerWithOutput(seat, output)
            else
                try manager.createVirtualPointer(seat);
        }
    }

    fn now(io: std.Io) u32 {
        return @truncate(@as(u64, @intCast(std.Io.Clock.awake.now(io).toMilliseconds())));
    }

    fn move(pointer: *client.zwlr.VirtualPointerV1, time: u32, position: desktop.Point) void {
        const extent = 1_000_000;
        pointer.motionAbsolute(time, @intFromFloat(position.x * extent), @intFromFloat(position.y * extent), extent, extent);
        pointer.frame();
    }

    pub fn input(self: *WaylandClient, io: std.Io, command: desktop.Input) desktop.InputError!void {
        if (command.if_focused) |id| {
            const expected = desktop.windowId(id) orelse return error.FocusChanged;
            if (self.windows.focused != expected or self.windows.requested_focus != expected)
                return error.FocusChanged;
        }
        const time = now(io);
        switch (command.gesture) {
            .click => |click| {
                const pointer = self.pointer orelse return error.InputUnavailable;
                move(pointer, time, click.at);
                for (0..click.count) |_| {
                    pointer.button(time, buttonCode(click.button), .pressed);
                    pointer.frame();
                    pointer.button(time, buttonCode(click.button), .released);
                    pointer.frame();
                }
            },
            .scroll => |scroll| {
                const pointer = self.pointer orelse return error.InputUnavailable;
                move(pointer, time, scroll.at);
                pointer.axisSource(.wheel);
                if (scroll.dx != 0) pointer.axisDiscrete(time, .horizontal_scroll, wheel(scroll.dx), scroll.dx);
                if (scroll.dy != 0) pointer.axisDiscrete(time, .vertical_scroll, wheel(scroll.dy), scroll.dy);
                pointer.frame();
            },
            .drag => |drag| {
                const pointer = self.pointer orelse return error.InputUnavailable;
                move(pointer, time, drag.from);
                pointer.button(time, buttonCode(drag.button), .pressed);
                pointer.frame();
                const steps = 12;
                for (1..steps + 1) |step| {
                    const t = @as(f64, @floatFromInt(step)) / steps;
                    move(pointer, time, .{
                        .x = drag.from.x + (drag.to.x - drag.from.x) * t,
                        .y = drag.from.y + (drag.to.y - drag.from.y) * t,
                    });
                }
                pointer.button(time, buttonCode(drag.button), .released);
                pointer.frame();
            },
            .key => |key| {
                const keyboard = self.keyboard orelse return error.InputUnavailable;
                try keyboard.press(time, key.key, key.modifiers);
            },
            .text => |text| {
                const keyboard = self.keyboard orelse return error.InputUnavailable;
                try keyboard.typeText(self.gpa, time, text);
            },
            .clipboard => |clip| {
                if (clip.paste and self.keyboard == null) return error.InputUnavailable;
                try self.clipboard.write(clip.text);
                if (clip.paste) try self.keyboard.?.press(time, "v", &.{.ctrl});
            },
        }
    }

    fn buttonCode(button: desktop.Button) u32 {
        return switch (button) {
            .left => 0x110,
            .right => 0x111,
            .middle => 0x112,
        };
    }

    fn wheel(steps: i32) wl.Fixed {
        return .fromDouble(@floatFromInt(steps * 15));
    }

    /// Only the actor reads the display. Call once after the stream becomes readable.
    pub fn dispatch(self: *WaylandClient) Error!void {
        if (self.display.prepareRead() and self.display.readEvents() != .SUCCESS)
            return error.WaylandDisconnected;
        if (self.display.dispatchPending() != .SUCCESS) return error.WaylandDisconnected;
        if (self.failure) |err| return err;
        if (self.windows.failure) |err| return err;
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
            .{ client.ext.DataControlManagerV1, &self.clipboard.manager },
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
            .window => |ev| self.windows.addWindow(ev.id),
            .seat => |ev| self.windows.addSeat(ev.id),
            .output => |ev| self.windows.addOutput(ev.id),
            .manage_start => {
                self.managed = true;
                self.windows.manage(manager);
            },
            .render_start => self.windows.render(manager),
            else => {},
        }
    }
};
