const std = @import("std");
const mcp = @import("stdx_mcp");
const lib = @import("lib");
const desktop = lib.desktop;
const Io = std.Io;
const schema = @import("schema.zig");

pub const McpServer = struct {
    pub const RunError = mcp.RunError;
    const Server = mcp.Server(McpServer);

    session: *lib.Session,
    bus: *lib.AppEventBus,

    pub fn run(self: *McpServer, io: std.Io, gpa: std.mem.Allocator) RunError!void {
        const server: Server = .{
            .context = self,
            .name = "aqua",
            .version = "0.0.0",
            .tools = &.{
                .{
                    .name = "session_info",
                    .description = "Get the session's Wayland and optional Xwayland displays and runtime directory.",
                    .handle = sessionInfo,
                },
                .{
                    .name = "spawn_client",
                    .description = "Launch argv without a shell. Optional absolute cwd, env overrides and backend (xwayland adds private DISPLAY). Returns pid and launch_id.",
                    .input_schema = schema.spawn,
                    .handle = spawnClient,
                },
                .{ .name = "list_programs", .description = "List all session launches, including running, exited and failed programs. Tracks the launched process, not windows.", .handle = listPrograms },
                .{ .name = "program_tail", .description = "Read recent stdout or stderr by launch_id, including after exit. Defaults to the last 4096 bytes of stderr.", .input_schema = schema.tail, .handle = programTail },
                .{
                    .name = "mouse_move",
                    .description = "Move the pointer on the virtual display using absolute normalized coordinates (0 to 1, origin top-left). Acknowledges queued input, not application processing.",
                    .input_schema =
                    \\{"type":"object","properties":{"x":{"type":"number","minimum":0,"maximum":1},"y":{"type":"number","minimum":0,"maximum":1}},"required":["x","y"],"additionalProperties":false}
                    ,
                    .handle = mouseMove,
                },
                .{ .name = "list_windows", .description = "List windows bottom to top and report keyboard focus.", .handle = listWindows },
                .{ .name = "focus_window", .description = "Raise a window and request keyboard focus.", .input_schema = schema.window_action, .handle = focusWindow },
                .{ .name = "close_window", .description = "Request a graceful close. Use wait_for to check that the window actually closed.", .input_schema = schema.window_action, .handle = closeWindow },
                .{ .name = "mouse_click", .description = "Move to normalized coordinates and click.", .input_schema = schema.click, .handle = mouseClick },
                .{ .name = "mouse_scroll", .description = "Move to normalized coordinates and scroll signed wheel steps (positive right/down).", .input_schema = schema.scroll, .handle = mouseScroll },
                .{ .name = "mouse_drag", .description = "Drag between two normalized points.", .input_schema = schema.drag, .handle = mouseDrag },
                .{ .name = "press_key", .description = "Press one XKB keysym, e.g. Return, optionally with ctrl, alt, shift or super.", .input_schema = schema.key, .handle = pressKey },
                .{ .name = "type_text", .description = "Type literal text into the focused client. Unsupported text is rejected before typing.", .input_schema = schema.text, .handle = typeText },
                .{ .name = "clipboard_read", .description = "Read UTF-8 text from the session clipboard.", .handle = clipboardRead },
                .{ .name = "clipboard_write", .description = "Replace the session clipboard with UTF-8 text.", .input_schema = schema.clipboard, .handle = clipboardWrite },
                .{ .name = "paste_text", .description = "Replace the clipboard and send Ctrl+V. Leaves the text on the clipboard.", .input_schema = schema.paste, .handle = pasteText },
                .{ .name = "accessibility_tree", .description = "Inspect AT-SPI roles, names, states, text, values and actions. Optionally start at a returned node ID.", .input_schema = schema.tree, .handle = accessibilityTree },
                .{ .name = "accessibility_action", .description = "Invoke one named AT-SPI action listed for a node, without moving the pointer.", .input_schema = schema.action, .handle = accessibilityAction },
                .{ .name = "screenshot", .description = "Capture the visible desktop as a PNG MCP image, optionally cropped.", .input_schema = schema.region, .handle = screenshot },
                .{ .name = "describe_desktop", .description = "Describe visible controls and OCR labels with pixel bounds and normalized centers.", .input_schema = schema.region, .handle = describeDesktop },
                .{ .name = "read_text", .description = "Read visible text with OCR and return localized text regions in reading order.", .input_schema = schema.region, .handle = readText },
                .{ .name = "find_text", .description = "Find all matching OCR labels and return their normalized centers. Does not click.", .input_schema = schema.find, .handle = findText },
                .{ .name = "wait_for", .description = "Wait for a window, focus, closure, or a visible OCR label.", .input_schema = schema.wait, .handle = waitFor },
            },
        };
        try server.run(io, gpa, .stdin(), .stdout());
    }

    fn sessionInfo(self: *McpServer, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        try self.session.ready.wait(req.io);
        try self.session.display_ready.wait(req.io);
        const size = try self.bus.outputSize(req.io);
        return req.toolResult(.{
            .mode = @tagName(self.session.mode),
            .wayland_display = self.session.wayland_display,
            .xwayland_display = self.session.xwayland_display,
            .xdg_runtime_dir = self.session.xdg_runtime_dir,
            .width = if (size) |output| output.width else null,
            .height = if (size) |output| output.height else null,
        });
    }

    fn spawnClient(self: *McpServer, req: mcp.Request) !mcp.Response {
        const Spawn = lib.AppEventBus.Spawn;
        const args = try req.decode(struct {
            argv: []const []const u8,
            cwd: ?[]const u8 = null,
            env: std.json.Value = .{ .object = .empty },
            backend: Spawn.Backend = .wayland,
        });
        if (args.env != .object) return error.InvalidParams;
        const env = try req.arena.alloc(Spawn.Variable, args.env.object.count());
        for (env, args.env.object.keys(), args.env.object.values()) |*v, key, value| {
            if (value != .string) return error.InvalidParams;
            v.* = .{ .key = key, .value = value.string };
        }
        const started = self.bus.spawnClient(req.io, .{
            .argv = args.argv,
            .cwd = args.cwd,
            .env = env,
            .backend = args.backend,
        }) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            error.InvalidArguments => return error.InvalidParams,
            else => return req.toolError(try std.fmt.allocPrint(req.arena, "Client launch failed: {t}", .{err})),
        };
        return req.toolResult(started);
    }

    fn listPrograms(self: *McpServer, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        return req.toolResult(.{ .programs = try self.session.programs.list(req.io, req.arena) });
    }

    fn programTail(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct {
            launch_id: usize,
            stream: lib.Programs.Stream = .stderr,
            max_bytes: usize = 4096,
        });
        if (args.launch_id == 0 or args.max_bytes == 0 or args.max_bytes > lib.Programs.limit) return error.InvalidParams;
        const output = try self.session.programs.read(req.io, req.arena, args.launch_id, args.stream, args.max_bytes) orelse
            return req.toolError("ProgramNotFound");
        return req.toolResult(output);
    }

    fn mouseMove(self: *McpServer, req: mcp.Request) !mcp.Response {
        const position = try req.decode(lib.AppEventBus.MouseMove);
        self.bus.mouseMove(req.io, position) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            error.InvalidCoordinates => return error.InvalidParams,
            else => return req.toolError(try std.fmt.allocPrint(req.arena, "Pointer movement failed: {t}", .{err})),
        };
        return req.toolResult(.{ .queued = true });
    }

    fn listWindows(self: *McpServer, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        const reply = self.bus.listWindows(req.io) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        return req.toolResult(.{ .windows = reply.value.windows, .focused_id = reply.value.focused_id });
    }

    fn focusWindow(self: *McpServer, req: mcp.Request) !mcp.Response {
        return self.windowAction(req, .focus);
    }

    fn closeWindow(self: *McpServer, req: mcp.Request) !mcp.Response {
        return self.windowAction(req, .close);
    }

    fn windowAction(self: *McpServer, req: mcp.Request, kind: @FieldType(desktop.WindowAction, "kind")) !mcp.Response {
        const args = try req.decode(struct { id: []const u8 });
        if (args.id.len == 0) return error.InvalidParams;
        self.bus.windowAction(req.io, args.id, kind) catch |err| return toolFailure(req, err);
        return req.toolResult(.{ .requested = true });
    }

    fn mouseClick(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct {
            x: f64,
            y: f64,
            button: desktop.Button = .left,
            count: u8 = 1,
            if_focused: ?[]const u8 = null,
        });
        return self.queueInput(req, .{ .if_focused = args.if_focused, .gesture = .{ .click = .{
            .at = .{ .x = args.x, .y = args.y },
            .button = args.button,
            .count = args.count,
        } } });
    }

    fn mouseScroll(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { x: f64, y: f64, dx: i32 = 0, dy: i32 = 0, if_focused: ?[]const u8 = null });
        return self.queueInput(req, .{ .if_focused = args.if_focused, .gesture = .{ .scroll = .{
            .at = .{ .x = args.x, .y = args.y },
            .dx = args.dx,
            .dy = args.dy,
        } } });
    }

    fn mouseDrag(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { from: desktop.Point, to: desktop.Point, button: desktop.Button = .left, if_focused: ?[]const u8 = null });
        return self.queueInput(req, .{ .if_focused = args.if_focused, .gesture = .{ .drag = .{
            .from = args.from,
            .to = args.to,
            .button = args.button,
        } } });
    }

    fn pressKey(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { key: []const u8, modifiers: []const desktop.Modifier = &.{}, if_focused: ?[]const u8 = null });
        return self.queueInput(req, .{ .if_focused = args.if_focused, .gesture = .{ .key = .{ .key = args.key, .modifiers = args.modifiers } } });
    }

    fn typeText(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { text: []const u8, if_focused: ?[]const u8 = null });
        return self.queueInput(req, .{ .if_focused = args.if_focused, .gesture = .{ .text = args.text } });
    }

    fn accessibilityTree(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(@FieldType(desktop.Access, "tree"));
        const reply = self.bus.access(req.io, .{ .tree = args }) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        return req.toolResult(reply.value);
    }

    fn accessibilityAction(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(@FieldType(desktop.Access, "action"));
        const reply = self.bus.access(req.io, .{ .action = args }) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        return req.toolResult(.{ .performed = true });
    }

    fn clipboardRead(self: *McpServer, req: mcp.Request) !mcp.Response {
        _ = try req.decode(struct {});
        const reply = self.bus.clipboardRead(req.io) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        return req.toolResult(.{ .text = reply.value });
    }

    fn clipboardWrite(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { text: []const u8 });
        return self.queueInput(req, .{ .gesture = .{ .clipboard = .{ .text = args.text, .paste = false } } });
    }

    fn pasteText(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(struct { text: []const u8, if_focused: ?[]const u8 = null });
        return self.queueInput(req, .{ .if_focused = args.if_focused, .gesture = .{ .clipboard = .{ .text = args.text, .paste = true } } });
    }

    fn queueInput(self: *McpServer, req: mcp.Request, command: desktop.Input) !mcp.Response {
        self.bus.input(req.io, command) catch |err| return toolFailure(req, err);
        return req.toolResult(.{ .queued = true });
    }

    const Region = struct { region: ?desktop.Rect = null };
    const Match = enum { exact, contains };
    const Search = struct {
        text: []const u8,
        match: Match = .contains,
        case_sensitive: bool = false,
        region: ?desktop.Rect = null,

        fn matches(self: Search, text: []const u8) bool {
            return switch (self.match) {
                .exact => if (self.case_sensitive) std.mem.eql(u8, text, self.text) else std.ascii.eqlIgnoreCase(text, self.text),
                .contains => if (self.case_sensitive)
                    std.mem.indexOf(u8, text, self.text) != null
                else
                    std.ascii.findIgnoreCase(text, self.text) != null,
            };
        }
    };

    const TextRegion = struct {
        text: []const u8,
        bounds: desktop.Rect,
        center: desktop.Point,

        fn fromNode(node: desktop.Node) TextRegion {
            return .{ .text = node.text, .bounds = node.bounds, .center = node.center };
        }
    };

    fn screenshot(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(Region);
        const reply = self.bus.observe(req.io, .{ .kind = .screenshot, .region = args.region }) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        const frame = reply.value;
        return req.toolImage(.{ .width = frame.width, .height = frame.height, .region = frame.region }, "image/png", frame.png);
    }

    fn describeDesktop(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(Region);
        const reply = self.bus.observe(req.io, .{ .kind = .describe, .region = args.region }) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        const frame = reply.value;
        return req.toolResult(.{ .width = frame.width, .height = frame.height, .nodes = frame.nodes });
    }

    fn readText(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(Region);
        const reply = self.bus.observe(req.io, .{ .kind = .ocr, .region = args.region }) catch |err| return toolFailure(req, err);
        defer reply.deinit();
        const frame = reply.value;
        const regions = try req.arena.alloc(TextRegion, frame.nodes.len);
        const lines = try req.arena.alloc([]const u8, frame.nodes.len);
        for (frame.nodes, regions, lines) |node, *region, *line| {
            region.* = .fromNode(node);
            line.* = node.text;
        }
        return req.toolResult(.{
            .width = frame.width,
            .height = frame.height,
            .text = try std.mem.join(req.arena, "\n", lines),
            .regions = regions,
        });
    }

    fn findText(self: *McpServer, req: mcp.Request) !mcp.Response {
        const search = try req.decode(Search);
        if (search.text.len == 0) return error.InvalidParams;
        return (try self.searchFrame(req, search, false)).?;
    }

    fn searchFrame(self: *McpServer, req: mcp.Request, search: Search, only_if_found: bool) !?mcp.Response {
        const reply = self.bus.observe(req.io, .{ .kind = .ocr, .region = search.region }) catch |err| return try toolFailure(req, err);
        defer reply.deinit();
        const frame = reply.value;
        var matches: std.ArrayList(TextRegion) = .empty;
        for (frame.nodes) |node| {
            if (search.matches(node.text)) try matches.append(req.arena, .fromNode(node));
        }
        if (only_if_found and matches.items.len == 0) return null;
        return try req.toolResult(.{ .width = frame.width, .height = frame.height, .matches = matches.items });
    }

    const WindowFilter = struct {
        id: ?[]const u8 = null,
        app_id: ?[]const u8 = null,
        title_contains: ?[]const u8 = null,

        fn matches(self: WindowFilter, window: desktop.Window) bool {
            if (self.id) |id| if (!std.mem.eql(u8, id, window.id)) return false;
            if (self.app_id) |id| if (!std.mem.eql(u8, id, window.app_id orelse return false)) return false;
            if (self.title_contains) |title| if (std.mem.indexOf(u8, window.title orelse return false, title) == null) return false;
            return true;
        }
    };

    const Condition = union(enum) { window: WindowFilter, focused: []const u8, closed: []const u8, text: Search };
    const WaitArgs = struct {
        window: ?WindowFilter = null,
        focused: ?[]const u8 = null,
        closed: ?[]const u8 = null,
        text: ?[]const u8 = null,
        match: ?Match = null,
        case_sensitive: ?bool = null,
        region: ?desktop.Rect = null,
        timeout_ms: u32 = 5000,

        fn condition(self: WaitArgs) !Condition {
            const count = @intFromBool(self.window != null) + @as(u8, @intFromBool(self.focused != null)) +
                @intFromBool(self.closed != null) + @intFromBool(self.text != null);
            if (count != 1 or self.timeout_ms == 0 or self.timeout_ms > 30000) return error.InvalidParams;
            if (self.text) |text| {
                if (text.len == 0) return error.InvalidParams;
                return .{ .text = .{
                    .text = text,
                    .match = self.match orelse .contains,
                    .case_sensitive = self.case_sensitive orelse false,
                    .region = self.region,
                } };
            }
            if (self.match != null or self.case_sensitive != null or self.region != null) return error.InvalidParams;
            if (self.window) |filter| {
                if (filter.id == null and filter.app_id == null and filter.title_contains == null) return error.InvalidParams;
                for ([_]?[]const u8{ filter.id, filter.app_id, filter.title_contains }) |field| {
                    if (field) |value| if (value.len == 0) return error.InvalidParams;
                }
                return .{ .window = filter };
            }
            if (self.focused) |id| {
                if (id.len == 0) return error.InvalidParams;
                return .{ .focused = id };
            }
            if (self.closed.?.len == 0) return error.InvalidParams;
            return .{ .closed = self.closed.? };
        }
    };

    fn waitFor(self: *McpServer, req: mcp.Request) !mcp.Response {
        const args = try req.decode(WaitArgs);
        const condition = try args.condition();
        const Outcome = union(enum) { observed: anyerror!mcp.Response, deadline: Io.Cancelable!void };
        var buffer: [2]Outcome = undefined;
        var select: Io.Select(Outcome) = .init(req.io, &buffer);
        defer select.cancelDiscard();
        const deadline = Io.Clock.awake.now(req.io).addDuration(.fromMilliseconds(args.timeout_ms));
        try select.concurrent(.observed, observeCondition, .{ self, req, condition });
        try select.concurrent(.deadline, Io.sleep, .{ req.io, .fromMilliseconds(args.timeout_ms), .awake });
        const outcome = try select.await();
        if (outcome == .observed and Io.Clock.awake.now(req.io).compare(.lt, deadline)) return outcome.observed;
        if (outcome == .deadline) try outcome.deadline;
        // The observer can still be using the request arena until canceled.
        select.cancelDiscard();
        return req.toolError(try std.fmt.allocPrint(req.arena, "Timeout waiting for {t}", .{@as(std.meta.Tag(Condition), condition)}));
    }

    fn observeCondition(self: *McpServer, req: mcp.Request, condition: Condition) anyerror!mcp.Response {
        if (condition == .text) {
            while (true) {
                if (try self.searchFrame(req, condition.text, true)) |response| return response;
                try Io.sleep(req.io, .fromMilliseconds(250), .awake);
            }
        }
        while (true) {
            const reply = self.bus.listWindows(req.io) catch |err| return toolFailure(req, err);
            defer reply.deinit();
            const state = reply.value;
            switch (condition) {
                .window => |filter| {
                    var windows: std.ArrayList(desktop.Window) = .empty;
                    for (state.windows) |window| if (filter.matches(window)) try windows.append(req.arena, window);
                    if (windows.items.len != 0) return req.toolResult(.{ .windows = windows.items });
                },
                .focused => |id| {
                    if (std.mem.eql(u8, state.focused_id orelse "", id)) return req.toolResult(.{ .focused_id = id });
                },
                .closed => |id| {
                    const number = desktop.windowId(id) orelse return toolFailure(req, error.WindowNotFound);
                    if (number > state.last_id) return toolFailure(req, error.WindowNotFound);
                    for (state.windows) |window| {
                        if (std.mem.eql(u8, window.id, id)) break;
                    } else return req.toolResult(.{ .closed = id });
                },
                .text => unreachable,
            }
            try self.bus.waitForWindowChange(req.io, state.revision, .none);
        }
    }

    fn toolFailure(req: mcp.Request, err: anyerror) !mcp.Response {
        return switch (err) {
            error.Canceled, error.OutOfMemory => err,
            error.InvalidCoordinates, error.InvalidArguments => error.InvalidParams,
            else => req.toolError(@errorName(err)),
        };
    }
};
