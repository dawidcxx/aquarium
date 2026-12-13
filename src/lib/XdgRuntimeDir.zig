const std = @import("std");

const Uuid = @import("stdx").Uuid;

pub const XdgRuntimeDir = struct {
    path: [:0]const u8,

    pub fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        configured_xdg_runtime: ?[]const u8,
    ) !XdgRuntimeDir {
        const base = configured_xdg_runtime orelse "/tmp";

        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/aqua-{f}", .{
            base,
            Uuid.v4(io),
        }, 0);
        errdefer gpa.free(path);

        try std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700));

        return .{ .path = path };
    }

    pub fn deinit(self: XdgRuntimeDir, gpa: std.mem.Allocator, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, self.path) catch {};
        gpa.free(self.path);
    }

    pub const display = "wayland-1";

    pub fn waylandSocketPath(self: XdgRuntimeDir, gpa: std.mem.Allocator) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}/" ++ display, .{self.path}, 0);
    }

    pub fn configPath(self: XdgRuntimeDir, gpa: std.mem.Allocator) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}/.config", .{self.path}, 0);
    }
};
