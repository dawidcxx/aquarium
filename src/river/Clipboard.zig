const std = @import("std");
const linux = std.os.linux;
const zio = @import("zio");
const lib = @import("lib");
const Bus = lib.AppEventBus;
const client = @import("wayland").client;
const wl = client.wl;
const Device = client.ext.DataControlDeviceV1;
const Offer = client.ext.DataControlOfferV1;
const Source = client.ext.DataControlSourceV1;
const Clipboard = @This();
const formats = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };
const Selection = struct { offer: *Offer, format: usize = formats.len };
const Pending = struct { callback: *wl.Callback, request: *Bus.ClipboardRequest };

io: std.Io,
gpa: std.mem.Allocator,
manager: ?*client.ext.DataControlManagerV1 = null,
device: ?*Device = null,
incoming: ?Selection = null,
selection: ?Selection = null,
source: ?*Source = null,
text: []const u8 = "",
pending: std.ArrayList(Pending) = .empty,
transfers: std.Io.Group = .init,

pub fn setup(self: *Clipboard, seat: *wl.Seat) !void {
    const manager = self.manager orelse return;
    self.device = try manager.getDataDevice(seat);
    self.device.?.setListener(*Clipboard, onDevice, self);
}

pub fn deinit(self: *Clipboard) void {
    self.transfers.cancel(self.io);
    for (self.pending.items) |item| {
        item.callback.destroy();
        item.request.complete(self.io, error.Canceled);
    }
    self.pending.deinit(self.gpa);
    if (self.incoming) |s| s.offer.destroy();
    if (self.selection) |s| s.offer.destroy();
    self.releaseSource();
    if (self.device) |d| d.destroy();
    if (self.manager) |m| m.destroy();
}

fn releaseSource(self: *Clipboard) void {
    if (self.source) |source| source.destroy();
    self.source = null;
    self.gpa.free(self.text);
    self.text = "";
}

pub fn write(self: *Clipboard, text: []const u8) lib.desktop.InputError!void {
    const device = self.device orelse return error.ClipboardUnavailable;
    const copy = try self.gpa.dupe(u8, text);
    errdefer self.gpa.free(copy);
    const source = try self.manager.?.createDataSource();
    source.setListener(*Clipboard, onSource, self);
    for (formats) |mime| source.offer(mime);
    device.setSelection(source);
    self.releaseSource();
    self.source = source;
    self.text = copy;
}

fn onSource(_: *Source, event: Source.Event, self: *Clipboard) void {
    switch (event) {
        .cancelled => self.releaseSource(),
        .send => |ev| {
            const copy = self.gpa.dupe(u8, self.text) catch {
                _ = linux.close(ev.fd);
                return;
            };
            self.transfers.concurrent(self.io, send, .{ self.gpa, self.io, ev.fd, copy }) catch {
                self.gpa.free(copy);
                _ = linux.close(ev.fd);
            };
        },
    }
}

fn onDevice(device: *Device, event: Device.Event, self: *Clipboard) void {
    switch (event) {
        .data_offer => |ev| {
            self.incoming = .{ .offer = ev.id };
            ev.id.setListener(*Clipboard, onOffer, self);
        },
        .selection => |ev| {
            if (self.selection) |old| old.offer.destroy();
            self.selection = if (ev.id != null) self.incoming else null;
            if (ev.id != null) self.incoming = null;
        },
        .primary_selection => |ev| if (ev.id) |offer| {
            offer.destroy();
            self.incoming = null;
        },
        .finished => {
            device.destroy();
            self.device = null;
        },
    }
}

fn onOffer(_: *Offer, event: Offer.Event, self: *Clipboard) void {
    const selection = &self.incoming.?;
    for (formats, 0..) |mime, i| {
        if (std.mem.eql(u8, mime, std.mem.span(event.offer.mime_type))) selection.format = @min(selection.format, i);
    }
}

// Wait for selection notifications from earlier writes on this connection.
pub fn read(self: *Clipboard, display: *wl.Display, request: *Bus.ClipboardRequest) void {
    if (self.device == null) return request.complete(self.io, error.ClipboardUnavailable);
    self.pending.ensureUnusedCapacity(self.gpa, 1) catch return request.complete(self.io, error.OutOfMemory);
    const callback = display.sync() catch return request.complete(self.io, error.OutOfMemory);
    self.pending.appendAssumeCapacity(.{ .callback = callback, .request = request });
    callback.setListener(*Clipboard, onSync, self);
}

fn onSync(callback: *wl.Callback, _: wl.Callback.Event, self: *Clipboard) void {
    defer callback.destroy();
    const request = self.pending.orderedRemove(0).request;
    const selection = self.selection orelse return request.complete(self.io, error.ClipboardEmpty);
    if (selection.format == formats.len) return request.complete(self.io, error.ClipboardNotText);
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS)
        return request.complete(self.io, error.ClipboardTransferFailed);
    defer _ = linux.close(fds[1]);
    selection.offer.receive(formats[selection.format], fds[1]);
    self.transfers.concurrent(self.io, receive, .{ self.gpa, self.io, fds[0], request }) catch {
        _ = linux.close(fds[0]);
        request.complete(self.io, error.ClipboardTransferFailed);
    };
}

// The producer can be this very Wayland connection. Only child tasks wait on
// pipes, so dispatch can service both ends even for large clipboard contents.
fn wait(io: std.Io, fd: i32, event: zio.ev.PipePoll.Event, deadline: std.Io.Timestamp) !void {
    if (std.Io.Clock.awake.now(io).compare(.gte, deadline)) return error.Timeout;
    var poll = zio.ev.PipePoll.init(fd, event);
    try zio.CompletionQueue.submitAndWait(&poll.c, .fromStd(.{ .deadline = .{ .clock = .awake, .raw = deadline } }));
    try poll.getResult();
}

fn nonblocking(fd: i32) bool {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    const bit: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    return linux.errno(flags) == .SUCCESS and linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | bit)) == .SUCCESS;
}

fn send(gpa: std.mem.Allocator, io: std.Io, fd: i32, text: []const u8) void {
    defer _ = linux.close(fd);
    defer gpa.free(text);
    if (!nonblocking(fd)) return;
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
    var rest = text;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) return else {
                rest = rest[n..];
            },
            .INTR => continue,
            .AGAIN => wait(io, fd, .write, deadline) catch return,
            else => return,
        }
    }
}

fn receive(gpa: std.mem.Allocator, io: std.Io, fd: i32, request: *Bus.ClipboardRequest) void {
    defer _ = linux.close(fd);
    request.complete(io, readText(gpa, io, fd));
}

fn readText(gpa: std.mem.Allocator, io: std.Io, fd: i32) Bus.ClipboardResult {
    if (!nonblocking(fd)) return error.ClipboardTransferFailed;
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                if (bytes.items.len + n > lib.desktop.clipboard_limit) return error.ClipboardTooLarge;
                try bytes.appendSlice(arena.allocator(), buf[0..n]);
            },
            .INTR => continue,
            .AGAIN => wait(io, fd, .read, deadline) catch return error.ClipboardTransferFailed,
            else => return error.ClipboardTransferFailed,
        }
    }
    if (!std.unicode.utf8ValidateSlice(bytes.items)) return error.ClipboardNotText;
    return .{ .arena = arena, .value = bytes.items };
}
