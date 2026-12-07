//! Route selection shared with inference and single-attempt auxiliary HTTP.
//! Every transfer uses libcurl_transport; login/quota/catalog requests do not
//! inherit inference retries or its persistent connection pool.
const std = @import("std");
const native = @import("libcurl_transport.zig");
const protocol = @import("../core/protocol.zig");
const WipingAllocator = @import("../core/config.zig").WipingAllocator;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
pub const StreamHead = native.StreamHead;
pub const BodySink = native.BodySink;

pub const Response = struct {
    status: u16,
    body: []const u8,

    pub fn deinit(self: Response, a: Allocator) void {
        var wipe: WipingAllocator = .{ .backing = a };
        wipe.allocator().free(self.body);
    }
};

fn firstNonempty(env: *const Env, lower: []const u8, upper: []const u8) ?[]const u8 {
    if (env.get(lower)) |v| if (v.len != 0) return v;
    if (env.get(upper)) |v| if (v.len != 0) return v;
    return null;
}

fn systemProxy(env: *const Env, url: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return firstNonempty(env, "https_proxy", "HTTPS_PROXY");
    if (std.ascii.startsWithIgnoreCase(url, "http://")) {
        // Uppercase HTTP_PROXY can be a CGI client-supplied Proxy header.
        if (env.get("REQUEST_METHOD") != null) {
            const v = env.get("http_proxy") orelse return null;
            return if (v.len == 0) null else v;
        }
        return firstNonempty(env, "http_proxy", "HTTP_PROXY");
    }
    return null;
}

fn checkEnv(v: []const u8) !void {
    if (v.len == 0 or v.len > 8192 or !native.safeField(v)) return error.InvalidProxyEnvironment;
}

/// Select from the supplied environment only. Return private route bytes;
/// explicit policy (even explicit direct) ignores NO_PROXY and ALL_PROXY.
pub fn selectRoute(a: Allocator, env: *const Env, base: []const u8, explicit_proxy: ?[]const u8, allow_system: bool) !native.Route {
    var route: native.Route = .{};
    if (env.get("CURL_CA_BUNDLE")) |ca| if (ca.len != 0) {
        try checkEnv(ca);
        route.ca_bundle = ca;
    };
    if (explicit_proxy) |url| {
        try native.validateUrl(url);
        route.proxy_url = url;
    } else if (allow_system) {
        if (systemProxy(env, base)) |url| {
            native.validateUrl(url) catch return error.InvalidProxyEnvironment;
            route.proxy_url = url;
            route.no_proxy = firstNonempty(env, "no_proxy", "NO_PROXY");
            if (route.no_proxy) |v| try checkEnv(v);
        }
    }
    return copyRoute(a, route);
}

pub fn copyRoute(a: Allocator, from: native.Route) !native.Route {
    var result: native.Route = .{};
    errdefer freeRoute(a, &result);
    inline for (.{ "proxy_url", "no_proxy", "ca_bundle" }) |key| {
        if (@field(from, key)) |v| @field(result, key) = try a.dupe(u8, v);
    }
    return result;
}

pub fn freeRoute(a: Allocator, route: *native.Route) void {
    var wipe: WipingAllocator = .{ .backing = a };
    inline for (.{ route.proxy_url, route.no_proxy, route.ca_bundle }) |v| if (v) |s| wipe.allocator().free(s);
    route.* = .{};
}

pub const Client = struct {
    allocator: Allocator,
    io: std.Io,
    route: native.Route,
    last_curl_code: ?u32 = null,

    pub fn initModel(a: Allocator, io: std.Io, env: *const Env, base: []const u8, proxy_url: ?[]const u8, allow_system: bool) !Client {
        return .{ .allocator = a, .io = io, .route = try selectRoute(a, env, base, proxy_url, allow_system) };
    }

    pub fn cloneRoute(self: *const Client, a: Allocator, io: std.Io) !Client {
        return .{ .allocator = a, .io = io, .route = try copyRoute(a, self.route) };
    }

    pub fn deinit(self: *Client) void {
        freeRoute(self.allocator, &self.route);
    }

    /// Trusted HTTPS endpoint (query permitted). Null means GET; an empty
    /// non-null body is a POST. The response limit counts actual body bytes.
    pub fn request(self: *Client, a: Allocator, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8, timeout_ms: u32, body_limit: usize, cancel: *const protocol.Cancellation) !Response {
        return self.bufferedRequest(a, url, headers, payload, timeout_ms, body_limit, cancel, .ordinary);
    }

    pub fn oauthTokenPost(self: *Client, a: Allocator, url: []const u8, headers: []const std.http.Header, payload: []const u8, timeout_ms: u32, body_limit: usize, cancel: *const protocol.Cancellation) !Response {
        return self.bufferedRequest(a, url, headers, payload, timeout_ms, body_limit, cancel, .oauth_tokens);
    }

    pub fn metadataGet(self: *Client, a: Allocator, url: []const u8, headers: []const std.http.Header, timeout_ms: u32, cancel: *const protocol.Cancellation) !Response {
        return self.bufferedRequest(a, url, headers, null, timeout_ms, null, cancel, .metadata);
    }

    fn bufferedRequest(self: *Client, a: Allocator, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8, timeout_ms: u32, body_limit: ?usize, cancel: *const protocol.Cancellation, policy: Buffer.Policy) !Response {
        self.last_curl_code = null;
        var wiping: WipingAllocator = .{ .backing = a };
        const owned = wiping.allocator();
        var body: Buffer = .{ .policy = policy, .a = owned, .io = self.io, .cancel = cancel, .start = std.Io.Clock.awake.now(self.io), .timeout_ms = timeout_ms };
        defer body.bytes.deinit(owned);
        try Buffer.check(&body);
        if (payload) |bytes| if (bytes.len > 1024 * 1024 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidPayload;
        const head = try self.send(owned, url, headers, payload, timeout_ms, body_limit, .{ .context = &body, .write_fn = Buffer.write, .check_fn = Buffer.check }, policy.mode());
        return body.finish(head);
    }

    pub fn streamJsonPost(self: *Client, a: Allocator, url: []const u8, headers: []const std.http.Header, payload: []const u8, timeout_ms: u32, sink: BodySink) !StreamHead {
        return self.send(a, url, headers, payload, timeout_ms, null, sink, .json_post);
    }

    fn send(self: *Client, a: Allocator, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8, timeout_ms: u32, limit: ?usize, sink: BodySink, mode: native.Mode) !StreamHead {
        var client: native.Client = .{};
        defer client.deinit();
        var facts: protocol.TransportDiagnostic = .{ .attempts = 1 };
        defer self.last_curl_code = facts.curl_code;
        return client.transfer(a, url, headers, payload, timeout_ms, limit, sink, self.route, &facts, mode) catch |err| switch (err) {
            error.PreSendTimeout => error.Timeout,
            error.PreSendConnect => error.CurlTransport,
            else => err,
        };
    }
};

const Buffer = struct {
    const Policy = enum {
        ordinary,
        oauth_tokens,
        metadata,

        fn mode(self: Policy) native.Mode {
            return if (self == .oauth_tokens) .oauth_token_post else .buffered_https;
        }
    };
    policy: Policy,
    a: Allocator,
    io: std.Io,
    cancel: *const protocol.Cancellation,
    start: std.Io.Timestamp,
    timeout_ms: u32,
    bytes: std.ArrayList(u8) = .empty,

    fn check(ctx: *anyopaque) !void {
        const self: *Buffer = @ptrCast(@alignCast(ctx));
        if (self.cancel.isRequested()) return error.Canceled;
        self.io.checkCancel() catch return error.Canceled;
        if (self.start.untilNow(self.io, .awake).toMilliseconds() >= self.timeout_ms) return error.Timeout;
    }
    fn write(ctx: *anyopaque, head: StreamHead, bytes: []const u8) !void {
        const self: *Buffer = @ptrCast(@alignCast(ctx));
        // The transport delivers the final head before delivering body bytes.
        if (self.policy == .metadata and head.status != 200) return error.MetadataHttpStatus;
        try self.bytes.appendSlice(self.a, bytes);
    }
    fn finish(self: *Buffer, head: StreamHead) !Response {
        // Reached only after a successful, complete transfer. A token response
        // must reach the rotation owner before it observes a late cancellation.
        const result = try self.bytes.toOwnedSlice(self.a);
        errdefer self.a.free(result);
        if (!self.policy.mode().keepCompletedTokens(head)) try check(self);
        return .{ .status = head.status, .body = result };
    }
};
