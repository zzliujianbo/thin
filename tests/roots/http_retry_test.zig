//! Numeric loopback only. The kernel refuses a bound-but-not-listening TCP
//! port; no fake connect, response, DNS, or curl implementation. Observe only
//! the backoff sleep, forward it unchanged to the real cancelable backend.
const std = @import("std");
const Io = std.Io;
const t = std.testing;
const Client = @import("llm/http.zig").Client;
const cfg = @import("core/config.zig");
const p = @import("core/protocol.zig");

const Server = struct {
    io: Io,
    listener: Io.net.Server,
    target: []const u8,
    mode: enum { success, before_head, mid_stream, rate_limit, server_error },
    ready: std.atomic.Value(bool) = .init(false),
    accepts: std.atomic.Value(usize) = .init(0),
    posts: std.atomic.Value(usize) = .init(0),

    fn enable(self: *Server) !void {
        if (std.c.listen(self.listener.socket.handle, 8) != 0) return error.FixtureListenFailed;
        self.ready.store(true, .release);
    }
    fn run(self: *Server) anyerror!void {
        while (!self.ready.load(.acquire)) try Io.sleep(self.io, .fromMilliseconds(1), .awake);
        const stream = try self.listener.accept(self.io);
        defer stream.close(self.io);
        _ = self.accepts.fetchAdd(1, .release);
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var r = stream.reader(self.io, &rb);
        var w = stream.writer(self.io, &wb);
        var server = std.http.Server.init(&r.interface, &w.interface);
        var req = try server.receiveHead();
        try t.expectEqual(std.http.Method.POST, req.head.method);
        // Origin-form for direct, absolute-form for an owned forward proxy.
        try t.expectEqualStrings(self.target, req.head.target);
        const size = req.head.content_length orelse return error.MissingLength;
        try t.expect(size <= 4096);
        var body: [4096]u8 = undefined;
        const reader = req.readerExpectNone(&.{});
        try reader.readSliceAll(body[0..@intCast(size)]);
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, body[0..@intCast(size)], .{});
        defer parsed.deinit();
        inline for (.{ "max_tokens", "max_completion_tokens", "max_output_tokens" }) |key|
            try t.expect(parsed.value.object.get(key) == null);
        _ = self.posts.fetchAdd(1, .release);
        switch (self.mode) {
            .before_head => return,
            .mid_stream => {
                try w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 9999\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n");
                try w.interface.flush();
            },
            .success => try req.respond("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }} }),
            .rate_limit, .server_error => try req.respond("{}", .{ .status = if (self.mode == .rate_limit) .too_many_requests else .service_unavailable, .keep_alive = false }),
        }
    }
};
// Scaled test backoffs keep repeated real-socket cases inside the enclosing
// fixture deadline. The daemon PTY separately exercises all production delays.
const test_delays_ms = [_]u32{ 100, 250, 500 };
const Gate = struct {
    server: *Server,
    cancellation: *p.Cancellation,
    enable_on: ?usize,
    cancel_on: ?usize,
    count: usize = 0,
    delays: [4]i64 = @splat(0),
    failed: bool = false,
    notices: usize = 0,

    fn progress(raw: *anyopaque, retry: p.RetryProgress) void {
        const gate: *Gate = @ptrCast(@alignCast(raw));
        const expected = test_delays_ms;
        if (gate.notices >= expected.len or gate.notices != gate.count or
            retry.ordinal != gate.notices + 1 or retry.delay_ms != expected[gate.notices]) gate.failed = true;
        gate.notices += 1;
    }
};
// Installed before starting client workers; read only after join. Poller sleeps
// for 5ms, the server uses a different unwrapped Io. The worker alone writes.
var active: *Gate = undefined;
fn observeSleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const gate = active;
    if (timeout == .duration) {
        const ms = timeout.duration.raw.toMilliseconds();
        if (std.mem.indexOfScalar(u32, &test_delays_ms, std.math.cast(u32, ms) orelse 0) != null) {
            if (gate.notices != gate.count + 1) gate.failed = true;
            if (gate.count < gate.delays.len) gate.delays[gate.count] = ms;
            gate.count += 1;
            if (gate.enable_on == gate.count) gate.server.enable() catch {
                gate.failed = true;
            };
            if (gate.cancel_on == gate.count) gate.cancellation.cancel();
        }
    }
    return gate.server.io.vtable.sleep(userdata, timeout);
}
fn bound(io: Io) !Io.net.Socket {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return address.bind(io, .{ .mode = .stream, .protocol = .tcp });
}
fn request(config: *const cfg.Config, cancel: *const p.Cancellation) p.Request {
    return .{
        .scope = .{ .connection = config.provider.base_url, .model = config.model.name, .protocol = .chat },
        .system = "offline fixture",
        .messages = &.{.{ .role = .user, .blocks = &.{.{ .text = "hello" }} }},
        .tools = &.{},
        .cancellation = cancel,
    };
}
