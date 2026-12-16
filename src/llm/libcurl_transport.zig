//! Single-attempt in-process HTTP transport. The parent serializes use with its
//! cancellable request mutex and owns all route bytes (including across clones).
const std = @import("std");
const p = @import("../core/protocol.zig");

pub const Mode = enum {
    json_post,
    buffered_https,
    oauth_token_post,

    pub fn keepCompletedTokens(self: Mode, head: StreamHead) bool {
        return self == .oauth_token_post and head.status >= 200 and head.status < 300;
    }
};

pub const StreamHead = struct {
    status: u16,
    is_sse: bool,
    missing_type: bool = false,

    // Codex may omit the MIME header. An explicit non-SSE type never qualifies.
    pub fn acceptsStream(self: StreamHead, codec: p.WireCodec) bool {
        return self.is_sse or (self.missing_type and codec == .codex_responses);
    }
};

pub const BodySink = struct {
    context: *anyopaque,
    write_fn: *const fn (*anyopaque, StreamHead, []const u8) anyerror!void,
    check_fn: ?*const fn (*anyopaque) anyerror!void = null,
};

/// Borrowed for one synchronous call. No process proxy environment lookup:
/// null is explicit direct; null no_proxy means *no* proxy bypasses.
/// Supply an environment-selected bypass list only with an environment route.
/// ca_bundle applies to origin TLS and, for HTTPS proxies, proxy TLS as well.
pub const Route = struct {
    proxy_url: ?[]const u8 = null,
    no_proxy: ?[]const u8 = null,
    ca_bundle: ?[]const u8 = null,
};

const Pool = opaque {};
const Call = extern struct {
    url: [*:0]const u8,
    proxy: [*:0]const u8,
    no_proxy: [*:0]const u8,
    ca_bundle: ?[*:0]const u8,
    headers: [*]const [*:0]const u8,
    header_count: usize,
    body: ?[*]const u8,
    body_len: usize,
    timeout_ms: u32,
    buffered_https: c_int,
    ctx: *anyopaque,
    check: *const fn (*anyopaque) callconv(.c) c_int,
    header: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) c_int,
    write: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) c_int,
};
const Facts = extern struct {
    code: c_int,
    admitted: c_int,
    route: c_int,
    reused: c_int,
    dns_us: i64,
    connect_us: i64,
    tls_us: i64,
    first_byte_us: i64,
    total_us: i64,
};
const Status = enum(c_int) {
    ok,
    failed,
    oom,
    timeout,
    pre_connect,
    callback,
    replay_blocked,
    unsupported,
    pre_timeout,

    fn check(self: Status) !void {
        return switch (self) {
            .ok => {},
            .failed, .callback => error.CurlTransport,
            .oom => error.OutOfMemory,
            .timeout => error.Timeout,
            .pre_timeout => error.PreSendTimeout,
            .pre_connect => error.PreSendConnect,
            .replay_blocked => error.PostReplayBlocked,
            .unsupported => error.UnsupportedCurlTransport,
        };
    }
};
// Unlike CURLOPT_ERRORBUFFER, this is static text for a CURLcode only: it
// cannot contain endpoints, certificates, headers or other transfer data.
extern fn curl_easy_strerror(c_int) [*:0]const u8;
pub fn codeDescription(code: u32) []const u8 {
    if (code > std.math.maxInt(c_int)) return "Unknown libcurl error";
    const text = std.mem.span(curl_easy_strerror(@intCast(code)));
    return text[0..@min(text.len, 128)];
}

extern fn thin_curl_open(*?*Pool) Status;
extern fn thin_curl_close(*Pool) void;
extern fn thin_curl_transfer(*Pool, *const Call, *Facts) Status;

pub const Client = struct {
    pool: ?*Pool = null,

    pub fn deinit(self: *Client) void {
        if (self.pool) |pool| thin_curl_close(pool);
        self.pool = null;
    }

    /// Single attempt. Only PreSendConnect/PreSendTimeout grant the outer loop permission
    /// to retry. Not seeing a response/body is never replay authority.
    pub fn streamPost(self: *Client, a: std.mem.Allocator, address: []const u8, headers: []const std.http.Header, payload: []const u8, timeout_ms: u32, body_limit: ?u32, sink: BodySink, route: Route, facts: *p.TransportDiagnostic) !StreamHead {
        return self.transfer(a, address, headers, payload, timeout_ms, if (body_limit) |limit| @as(usize, limit) else null, sink, route, facts, .json_post);
    }

    /// Null payload selects GET only in buffered_https mode. All other calls
    /// are POSTs, even when the supplied payload is empty.
    pub fn transfer(self: *Client, a: std.mem.Allocator, address: []const u8, headers: []const std.http.Header, payload: ?[]const u8, timeout_ms: u32, body_limit: ?usize, sink: BodySink, route: Route, facts: *p.TransportDiagnostic, mode: Mode) !StreamHead {
        facts.* = .{ .attempts = facts.attempts };
        var stream = Stream{ .sink = sink, .remaining = body_limit, .facts = facts };
        try stream.check();
        if (timeout_ms == 0) return error.Timeout;
        try validateEndpoint(address, mode != .json_post);
        if (route.proxy_url) |url| try validateUrl(url);
        if (route.no_proxy) |v| if (!safeField(v) or v.len > 8192) return error.InvalidProxyEnvironment;
        if (route.ca_bundle) |v| if (v.len == 0 or !safeField(v) or v.len > 8192) return error.InvalidProxyEnvironment;
        if (headers.len > 16) return error.InvalidHeader;
        if (payload) |body| {
            if (body.len > std.math.maxInt(i64)) return error.InvalidPayload;
        } else if (mode != .buffered_https) return error.InvalidPayload;

        const url = try a.dupeSentinel(u8, address, 0);
        defer {
            std.crypto.secureZero(u8, url);
            a.free(url);
        }
        const proxy = try a.dupeSentinel(u8, route.proxy_url orelse "", 0);
        defer a.free(proxy);
        const bypass = try a.dupeSentinel(u8, route.no_proxy orelse "", 0);
        defer a.free(bypass);
        const ca = if (route.ca_bundle) |v| try a.dupeSentinel(u8, v, 0) else null;
        defer if (ca) |v| a.free(v);

        var lines: [16][*:0]const u8 = undefined;
        var owned: [16][:0]u8 = undefined;
        var n: usize = 0;
        defer for (owned[0..n]) |line| {
            std.crypto.secureZero(u8, line);
            a.free(line);
        };
        var has_content_type = false;
        var has_encoding = false;
        for (headers) |h| {
            if (h.name.len > 128 or !token(h.name) or h.value.len > 16416 or !safeField(h.value)) return error.InvalidHeader;
            // These belong exclusively to the transport. Never let a caller
            // change routing, message boundaries, proxy credentials or expect.
            inline for (.{ "host", "content-length", "transfer-encoding", "expect", "proxy-authorization", "proxy-connection", "cookie", "connection", "upgrade" }) |reserved| {
                if (std.ascii.eqlIgnoreCase(h.name, reserved)) return error.InvalidHeader;
            }
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                if (mode == .json_post or has_content_type) return error.InvalidHeader;
                has_content_type = true;
            } else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
                if (mode == .json_post or has_encoding or !std.ascii.eqlIgnoreCase(h.value, "identity")) return error.InvalidHeader;
                has_encoding = true;
            }
            const line = try a.allocSentinel(u8, h.name.len + 2 + h.value.len, 0);
            @memcpy(line[0..h.name.len], h.name);
            @memcpy(line[h.name.len..][0..2], ": ");
            @memcpy(line[h.name.len + 2 ..], h.value);
            owned[n] = line;
            lines[n] = line.ptr;
            n += 1;
        }
        try stream.check();
        if (self.pool == null) try thin_curl_open(&self.pool).check();
        errdefer self.deinit();
        var raw: Facts = undefined;
        const result = thin_curl_transfer(self.pool.?, &.{
            .url = url,
            .proxy = proxy,
            .no_proxy = bypass,
            .ca_bundle = if (ca) |v| v.ptr else null,
            .headers = &lines,
            .header_count = n,
            .body = if (payload) |body| (if (body.len == 0) "" else body.ptr) else null,
            .body_len = if (payload) |body| body.len else 0,
            .timeout_ms = timeout_ms,
            .buffered_https = @intFromBool(mode != .json_post),
            .ctx = &stream,
            .check = Stream.checkCb,
            .header = Stream.headerCb,
            .write = Stream.bodyCb,
        }, &raw);
        facts.request_admitted = raw.admitted != 0;
        facts.connection_reused = if (raw.reused < 0) null else raw.reused != 0;
        facts.replay_blocked = result == .replay_blocked;
        facts.curl_code = if (raw.code >= 0) @intCast(raw.code) else null;
        facts.route = switch (raw.route) {
            1 => .direct,
            2 => .proxy,
            else => .unknown,
        };
        facts.dns_us = timing(raw.dns_us);
        facts.connect_us = timing(raw.connect_us);
        facts.tls_us = timing(raw.tls_us);
        facts.first_byte_us = timing(raw.first_byte_us);
        facts.elapsed_ms = if (timing(raw.total_us)) |us| us / 1000 else null;
        return stream.finish(result, mode);
    }
};

fn timing(n: i64) ?u64 {
    return if (n >= 0) @intCast(n) else null;
}
pub fn safeField(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (cp < 32 or (cp >= 127 and cp <= 159)) return false;
    return true;
}
pub fn validateUrl(url: []const u8) !void {
    try validateEndpoint(url, false);
}

fn validateEndpoint(url: []const u8, https_with_query: bool) !void {
    if (url.len > 8192 or !safeField(url) or std.mem.indexOfAny(u8, url, " \\") != null) return error.InvalidUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "https") and (https_with_query or !std.ascii.eqlIgnoreCase(uri.scheme, "http"))) or
        uri.host == null or uri.host.?.isEmpty() or uri.user != null or uri.password != null or
        uri.fragment != null or (!https_with_query and uri.query != null)) return error.InvalidUrl;
}
fn token(bytes: []const u8) bool {
    for (bytes) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return bytes.len != 0;
}

/// libcurl calls header() with a complete line, independently of write(). No
/// header or body buffers, and no need to coalesce SSE events at this layer.
const Stream = struct {
    sink: BodySink,
    facts: *p.TransportDiagnostic,
    remaining: ?usize,
    err: ?anyerror = null,
    head: ?StreamHead = null,
    pending: ?StreamHead = null,
    declared: ?u64 = null,
    head_bytes: usize = 0,
    head_count: u8 = 0,

    fn check(self: *Stream) !void {
        if (self.sink.check_fn) |f| f(self.sink.context) catch |err| return normalize(err);
    }
    fn finish(self: *Stream, result: Status, mode: Mode) !StreamHead {
        if (self.err) |err| return err;
        // A head or plausible token JSON prefix is not a completed rotation.
        if (result != .ok or self.head == null or !mode.keepCompletedTokens(self.head.?)) try self.check();
        try result.check();
        return self.head orelse error.InvalidHttpHead;
    }
    fn normalize(err: anyerror) anyerror {
        return if (err == error.RequestTimeout) error.Timeout else err;
    }
    fn abort(self: *Stream, err: anyerror) c_int {
        if (self.err == null) self.err = normalize(err);
        return 1;
    }
    fn checkCb(ctx: *anyopaque) callconv(.c) c_int {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.check() catch |err| return self.abort(err);
        return 0;
    }
    fn headerCb(ctx: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) c_int {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.check() catch |err| return self.abort(err);
        self.header(ptr[0..len]) catch |err| return self.abort(err);
        return 0;
    }
    fn bodyCb(ctx: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) c_int {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (len == 0) return 0;
        self.facts.response_body_seen = true;
        self.check() catch |err| return self.abort(err);
        const head = self.head orelse return self.abort(error.InvalidHttpHead);
        if (self.remaining) |*rem| {
            if (len > rem.*) return self.abort(error.CurlResponseTooLarge);
            rem.* -= len;
        }
        self.sink.write_fn(self.sink.context, head, ptr[0..len]) catch |err| return self.abort(err);
        return 0;
    }
    fn header(self: *Stream, bytes: []const u8) !void {
        if (bytes.len > 65536 - self.head_bytes or !std.mem.endsWith(u8, bytes, "\r\n")) return error.InvalidHttpHead;
        self.head_bytes += bytes.len;
        const line = bytes[0 .. bytes.len - 2];
        // After the final origin head libcurl may deliver HTTP chunk trailers.
        // They are not status, content type, body bytes, or a second response.
        if (self.head != null) return;
        if (self.pending == null) {
            if (self.head_count == 8 or line.len < 12 or
                (!std.mem.startsWith(u8, line, "HTTP/1.1 ") and !std.mem.startsWith(u8, line, "HTTP/1.0 ")) or
                (line.len > 12 and line[12] != ' ')) return error.InvalidHttpHead;
            for (line[9..12]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidHttpHead;
            const status = std.fmt.parseInt(u16, line[9..12], 10) catch return error.InvalidHttpHead;
            if (status < 100 or status > 599 or status == 101) return error.InvalidHttpHead;
            self.head_count += 1;
            self.declared = null;
            self.pending = .{ .status = status, .is_sse = false, .missing_type = true };
            return;
        }
        const pending = &self.pending.?;
        if (line.len == 0) {
            if (pending.status >= 200) {
                self.head = pending.*;
                self.facts.http_status = pending.status;
                self.facts.response_head_seen = true;
                if (self.remaining) |rem| if (self.declared) |n| if (n > rem) return error.CurlResponseTooLarge;
                // Deliver head promptly (even with no body) to the existing
                // typed sink; an empty slice is not evidence of a body byte.
                try self.sink.write_fn(self.sink.context, pending.*, "");
            }
            self.pending = null;
            return;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHttpHead;
        const name = line[0..colon];
        if (!token(name)) return error.InvalidHttpHead;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        for (value) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidHttpHead;
        if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            if (!pending.missing_type) return error.InvalidHttpHead;
            pending.missing_type = false;
            var parts = std.mem.splitScalar(u8, value, ';');
            pending.is_sse = std.ascii.eqlIgnoreCase(std.mem.trim(u8, parts.first(), " \t"), "text/event-stream");
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (self.declared != null or value.len == 0) return error.InvalidHttpHead;
            for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidHttpHead;
            self.declared = std.fmt.parseInt(u64, value, 10) catch return error.InvalidHttpHead;
        }
    }
};
