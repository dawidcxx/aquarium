const std = @import("std");

const lib = @import("lib");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    const configured_xdg_runtime = init.environ_map.get("XDG_RUNTIME_DIR");

    const xdg_runtime_dir = try lib.XdgRuntimeDir.create(alloc, io, configured_xdg_runtime);
    defer xdg_runtime_dir.deinit(alloc, io);
}
