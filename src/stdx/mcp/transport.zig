const std = @import("std");
const Io = std.Io;
const json = std.json;
const rpc = @import("rpc.zig");
const eql = std.mem.eql;

const Request = rpc.Request;
const Response = rpc.Response;
pub const RunError = Io.File.Reader.Error || Io.File.Writer.Error || Io.ConcurrentError ||
    std.mem.Allocator.Error || error{StreamTooLong};

const max_requests = 16;
const max_line = 1024 * 1024;
const Event = union(enum) {
    line: (Io.File.Reader.Error || error{StreamTooLong})!?[]const u8,
    done: *Job,
};
const Events = Io.Queue(Event);

fn readLine(io: Io, reader: *Io.File.Reader, events: *Events) void {
    const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.ReadFailed => reader.err.?,
        error.StreamTooLong => error.StreamTooLong,
    };
    events.putOneUncancelable(io, .{ .line = line }) catch unreachable;
}

const Job = struct {
    task: ?Io.Future(RunError!?Response) = null,
    message: json.Parsed(json.Value) = undefined,
    id: json.Value = undefined,

    fn release(self: *Job, io: Io) void {
        if (self.task) |*task| {
            _ = task.cancel(io) catch {};
            self.message.deinit();
            self.task = null;
        }
    }
};

pub fn Transport(comptime Server: type) type {
    return struct {
        const Self = @This();
        server: Server,
        io: Io,
        gpa: std.mem.Allocator,
        output: Io.File,
        jobs: [max_requests]Job = @splat(.{}),
        events: Events = undefined,

        pub fn run(self: *Self, input: Io.File) RunError!void {
            const io = self.io;
            const gpa = self.gpa;
            const buffer = try gpa.alloc(u8, max_line + 1);
            defer gpa.free(buffer);
            var reader = input.readerStreaming(io, buffer);
            // Each worker and the reader publish exactly one event before being joined.
            var storage: [max_requests + 1]Event = undefined;
            self.events = Events.init(&storage);
            defer for (&self.jobs) |*job| job.release(io);

            var reading = try io.concurrent(readLine, .{ io, &reader, &self.events });
            defer reading.cancel(io);
            while (true) switch (self.events.getOne(io) catch |err| switch (err) {
                error.Closed => unreachable,
                error.Canceled => return error.Canceled,
            }) {
                .line => |line| {
                    reading.await(io);
                    const bytes = try line orelse return;
                    try self.receive(bytes);
                    reading = try io.concurrent(readLine, .{ io, &reader, &self.events });
                },
                .done => |job| {
                    defer job.release(io);
                    if (try job.task.?.await(io)) |response| try self.send(response);
                },
            };
        }

        fn receive(self: *Self, line: []const u8) RunError!void {
            const parsed = json.parseFromSlice(json.Value, self.gpa, line, .{ .allocate = .alloc_always }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                const req: Request = .{ .io = self.io, .arena = arena.allocator() };
                return self.send(try req.failure(-32700, "Parse error"));
            };
            var handed_off = false;
            defer if (!handed_off) parsed.deinit();
            const value = parsed.value;
            var req: Request = .{ .io = self.io, .arena = parsed.arena.allocator() };
            if (value != .object or !eql(u8, rpc.string(value.object, "jsonrpc") orelse "", "2.0"))
                return self.send(try req.failure(-32600, "Invalid Request"));
            const method = rpc.string(value.object, "method") orelse
                return self.send(try req.failure(-32600, "Invalid Request"));
            const id = value.object.get("id") orelse {
                if (eql(u8, method, "notifications/cancelled"))
                    cancelRequest(self.io, &self.jobs, value.object.get("params") orelse return);
                return;
            };
            if (id != .integer and id != .string)
                return self.send(try req.failure(-32600, "Invalid Request"));
            req.id = id;
            if (value.object.get("params")) |params| {
                if (params != .object) return self.send(try req.failure(-32602, "Invalid params"));
                req.params = params.object;
            }

            var available: ?*Job = null;
            for (&self.jobs) |*job| {
                if (job.task == null) {
                    available = job;
                } else if (rpc.sameId(job.id, id)) return self.send(try req.failure(-32600, "Duplicate request id"));
            }
            const handler = switch (try self.server.route(method, &req)) {
                .reply => |response| return self.send(response),
                .call => |handler| handler,
            };
            const job = available orelse return self.send(try req.failure(-32000, "Server busy"));
            job.id = id;
            job.message = parsed;
            job.task = try self.io.concurrent(execute, .{ self, handler, req, job });
            handed_off = true;
        }

        fn send(self: *Self, response: Response) !void {
            try self.output.writeStreamingAll(self.io, response.bytes);
        }

        fn execute(self: *Self, handler: Server.Handler, req: Request, job: *Job) RunError!?Response {
            defer self.events.putOneUncancelable(req.io, .{ .done = job }) catch unreachable;
            return handler(self.server.context, req) catch |err| switch (err) {
                error.Canceled => null,
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidParams => try req.failure(-32602, "Invalid params"),
                else => try req.failure(-32603, "Internal error"),
            };
        }
    };
}

fn cancelRequest(io: Io, jobs: []Job, params: json.Value) void {
    if (params != .object) return;
    const id = params.object.get("requestId") orelse return;
    for (jobs) |*job| {
        if (job.task != null and rpc.sameId(job.id, id)) {
            _ = job.task.?.cancel(io) catch {};
            return;
        }
    }
}
