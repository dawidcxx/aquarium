const std = @import("std");
const desktop = @import("lib").desktop;
const client = @import("wayland").client;
const xkb = @import("xkbcommon");

const Keyboard = @This();
const Key = struct { code: u32, mods: u32 };
const VirtualKeyboard = client.zwp.VirtualKeyboardV1;

proxy: *VirtualKeyboard,
map: *xkb.struct_xkb_keymap,
/// The compositor reads the keymap fd when the request is flushed, which
/// happens after this function returns. Keep it open for the session.
keymap_fd: std.posix.fd_t,

pub fn init(io: std.Io, manager: *client.zwp.VirtualKeyboardManagerV1, seat: *client.wl.Seat) error{ Canceled, OutOfMemory, InputUnavailable }!Keyboard {
    const ctx = xkb.xkb_context_new(xkb.XKB_CONTEXT_NO_FLAGS) orelse return error.InputUnavailable;
    defer xkb.xkb_context_unref(ctx);
    const map = xkb.xkb_keymap_new_from_names(ctx, null, xkb.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.InputUnavailable;
    errdefer xkb.xkb_keymap_unref(map);
    const map_string = xkb.xkb_keymap_get_as_string(map, xkb.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return error.InputUnavailable;
    defer std.c.free(@ptrCast(map_string));
    const bytes = std.mem.span(@as([*:0]const u8, map_string));

    const fd = std.posix.memfd_create("aquarium-keymap", std.os.linux.MFD.CLOEXEC) catch return error.InputUnavailable;
    errdefer _ = std.os.linux.close(fd);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.writeStreamingAll(io, bytes[0 .. bytes.len + 1]) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.InputUnavailable,
    };
    const proxy = try manager.createVirtualKeyboard(seat);
    proxy.keymap(1, fd, @intCast(bytes.len + 1));
    return .{ .proxy = proxy, .map = map, .keymap_fd = fd };
}

pub fn deinit(self: Keyboard) void {
    self.proxy.destroy();
    _ = std.os.linux.close(self.keymap_fd);
    xkb.xkb_keymap_unref(self.map);
}

pub fn press(self: Keyboard, time: u32, name: []const u8, modifiers: []const desktop.Modifier) desktop.InputError!void {
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const symbol = xkb.xkb_keysym_from_name(buf[0..name.len :0].ptr, xkb.XKB_KEYSYM_NO_FLAGS);
    var key = self.find(symbol) orelse return error.UnsupportedKey;
    for (modifiers) |modifier| {
        const index = xkb.xkb_keymap_mod_get_index(self.map, switch (modifier) {
            .shift => "Shift",
            .ctrl => "Control",
            .alt => "Mod1",
            .super => "Mod4",
        });
        if (index >= 32) return error.UnsupportedKey;
        key.mods |= @as(u32, 1) << @intCast(index);
    }
    self.send(time, key);
}

pub fn typeText(self: Keyboard, gpa: std.mem.Allocator, time: u32, text: []const u8) desktop.InputError!void {
    const view = std.unicode.Utf8View.initUnchecked(text);
    var iter = view.iterator();
    const keys = try gpa.alloc(Key, text.len);
    defer gpa.free(keys);
    var count: usize = 0;
    while (iter.nextCodepoint()) |cp| {
        if (cp < 32 or cp == 127) return error.UnsupportedText;
        keys[count] = self.find(xkb.xkb_utf32_to_keysym(cp)) orelse return error.UnsupportedText;
        count += 1;
    }
    for (keys[0..count]) |key| self.send(time, key);
}

fn find(self: Keyboard, symbol: u32) ?Key {
    if (symbol == 0) return null;
    var code = @max(xkb.xkb_keymap_min_keycode(self.map), 8);
    while (code <= xkb.xkb_keymap_max_keycode(self.map)) : (code += 1) {
        const levels = xkb.xkb_keymap_num_levels_for_key(self.map, code, 0);
        for (0..levels) |index| {
            const level: u32 = @intCast(index);
            var symbols: [*c]const u32 = null;
            const count = xkb.xkb_keymap_key_get_syms_by_level(self.map, code, 0, level, &symbols);
            if (count <= 0) continue;
            for (symbols[0..@intCast(count)]) |candidate| {
                if (candidate != symbol) continue;
                var masks: [8]u32 = undefined;
                const n = xkb.xkb_keymap_key_get_mods_for_level(self.map, code, 0, level, &masks, masks.len);
                if (n != 0) return .{ .code = code - 8, .mods = masks[0] };
            }
        }
    }
    return null;
}

fn send(self: Keyboard, time: u32, key: Key) void {
    self.proxy.modifiers(key.mods, 0, 0, 0);
    self.proxy.key(time, key.code, 1);
    self.proxy.key(time, key.code, 0);
    self.proxy.modifiers(0, 0, 0, 0);
}
