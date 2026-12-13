const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Many producers, exactly one consumer. An unbuffered send transfers ownership
/// to the consumer; closing the inbox wakes producers still waiting to send.
pub fn EventBus(comptime Message: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        queue: Io.Queue(Message) = .init(&.{}),

        pub fn send(self: *Self, io: Io, message: Message) (Io.QueueClosedError || Io.Cancelable)!void {
            try self.queue.putOne(io, message);
        }

        pub fn receive(self: *Self, io: Io) (Io.QueueClosedError || Io.Cancelable)!Message {
            return self.queue.getOne(io);
        }

        pub fn close(self: *Self, io: Io) void {
            self.queue.close(io);
        }

        fn RequestType(comptime tag: std.meta.Tag(Message)) type {
            return std.meta.Child(@FieldType(Message, @tagName(tag)));
        }

        fn CallResult(comptime tag: std.meta.Tag(Message)) type {
            const Errors = Allocator.Error || Io.QueueClosedError || Io.Cancelable;
            const Result = RequestType(tag).Result;
            return switch (@typeInfo(Result)) {
                .error_union => |info| (Errors || info.error_set)!info.payload,
                else => Errors!Result,
            };
        }

        /// Request variants contain *Request(Payload, Result). Payload.clone
        /// copies borrowed data into the request arena before handoff.
        /// After acceptance, cancellation abandons only the caller's reply.
        pub fn call(
            self: *Self,
            io: Io,
            comptime tag: std.meta.Tag(Message),
            payload: RequestType(tag).Payload,
        ) CallResult(tag) {
            const request = try RequestType(tag).create(self.gpa, payload);
            defer request.release();
            self.send(io, @unionInit(Message, @tagName(tag), request)) catch |err| {
                request.release();
                return err;
            };
            // The consumer owns the second reference after successful handoff.
            try request.ready.wait(io);
            return request.takeResult();
        }
    };
}

/// The consumer must complete every accepted request exactly once. Owned
/// results can implement deinit() for cleanup when a caller abandons its reply.
pub fn Request(comptime PayloadType: type, comptime ResultType: type) type {
    return struct {
        const Self = @This();
        pub const Payload = PayloadType;
        pub const Result = ResultType;

        arena: std.heap.ArenaAllocator,
        payload: Payload,
        refs: std.atomic.Value(u8) = .init(2),
        ready: Io.Event = .unset,
        result: ?Result = null,

        const Value = switch (@typeInfo(Result)) {
            .error_union => |info| info.payload,
            else => Result,
        };
        const owns_result = @typeInfo(Value) == .@"struct" and @hasDecl(Value, "deinit");

        fn create(gpa: Allocator, payload: Payload) Allocator.Error!*Self {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const alloc = arena.allocator();
            const request = try alloc.create(Self);
            const owned = try payload.clone(alloc);
            request.* = .{ .arena = arena, .payload = owned };
            return request;
        }

        fn release(self: *Self) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                if (owns_result) {
                    if (self.result) |result| switch (@typeInfo(Result)) {
                        .error_union => if (result) |value| value.deinit() else |_| {},
                        else => result.deinit(),
                    };
                }
                var arena = self.arena;
                arena.deinit();
            }
        }

        fn takeResult(self: *Self) Result {
            const result = self.result.?;
            self.result = null;
            return result;
        }

        pub fn complete(self: *Self, io: Io, result: Result) void {
            self.result = result;
            self.ready.set(io);
            self.release();
        }
    };
}

const TestPayload = struct {
    text: []const u8,
    copied: ?*Io.Event = null,

    pub fn clone(self: TestPayload, alloc: Allocator) Allocator.Error!TestPayload {
        const text = try alloc.dupe(u8, self.text);
        if (self.copied) |event| event.set(std.testing.io);
        return .{ .text = text };
    }
};

const TestMessage = union(enum) {
    query: *Request(TestPayload, error{Rejected}!usize),
    notify: usize,
};
const TestBus = EventBus(TestMessage);

fn testCall(bus: *TestBus, payload: TestPayload) !usize {
    return bus.call(std.testing.io, .query, payload);
}

test "request replies and actor errors reach producers" {
    const testing = std.testing;
    const io = testing.io;
    var bus: TestBus = .{ .gpa = testing.allocator };
    defer bus.close(io);

    var first = try io.concurrent(testCall, .{ &bus, TestPayload{ .text = "first" } });
    defer _ = first.cancel(io) catch {};
    var second = try io.concurrent(testCall, .{ &bus, TestPayload{ .text = "second" } });
    defer _ = second.cancel(io) catch {};
    for (0..2) |_| {
        const request = (try bus.receive(io)).query;
        if (std.mem.eql(u8, request.payload.text, "first"))
            request.complete(io, 42)
        else
            request.complete(io, error.Rejected);
    }
    try testing.expectEqual(@as(usize, 42), try first.await(io));
    try testing.expectError(error.Rejected, second.await(io));
}

test "canceling an accepted request preserves owned payload until completion" {
    const testing = std.testing;
    const io = testing.io;
    var bus: TestBus = .{ .gpa = testing.allocator };
    defer bus.close(io);
    var source = "hello".*;
    var caller = try io.concurrent(testCall, .{ &bus, TestPayload{ .text = &source } });
    defer _ = caller.cancel(io) catch {};
    const request = (try bus.receive(io)).query;
    defer request.complete(io, 5);
    try testing.expectError(error.Canceled, caller.cancel(io));
    @memset(&source, 'x');
    try testing.expectEqualStrings("hello", request.payload.text);
}

test "cancellation and close before handoff release request storage" {
    const testing = std.testing;
    const io = testing.io;
    var bus: TestBus = .{ .gpa = testing.allocator };
    defer bus.close(io);

    var copied: Io.Event = .unset;
    var caller = try io.concurrent(testCall, .{ &bus, TestPayload{ .text = "pending", .copied = &copied } });
    defer _ = caller.cancel(io) catch {};
    try copied.wait(io);
    try testing.expectError(error.Canceled, caller.cancel(io));

    copied = .unset;
    var pending = try io.concurrent(testCall, .{ &bus, TestPayload{ .text = "closing", .copied = &copied } });
    defer _ = pending.cancel(io) catch {};
    try copied.wait(io);
    bus.close(io);
    try testing.expectError(error.Closed, pending.await(io));
    try testing.expectError(error.Closed, bus.call(io, .query, .{ .text = "closed" }));
}
