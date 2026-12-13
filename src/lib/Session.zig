const std = @import("std");
const ProgramOptions = @import("ProgramOptions.zig").ProgramOptions;

pub const Session = struct {
    mode: ProgramOptions.Mode,
    wayland_display: []const u8,
    xdg_runtime_dir: []const u8,
    display_ready: std.Io.Event = .unset,
    display_buffer: [32]u8 = undefined,
    xwayland_display: ?[]const u8 = null,
    programs: @import("Programs.zig") = .{},
    ready: std.Io.Event = .unset,
    accessibility_ready: std.Io.Event = .unset,
    accessibility_address: ?[:0]const u8 = null,
};
