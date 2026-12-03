//! OpenAI 兼容 HTTP 客户端：发送 Chat Completions / Responses 请求，以 SSE 流式读取结果，
//! 并把 HTTP 错误、超时、取消统一映射为 p.Outcome。
const std = @import("std");
const p = @import("../core/protocol.zig");
const cfg = @import("../core/config.zig");
const codex_auth = @import("../core/codex_auth.zig");
const codex_base = "https://chatgpt.com/backend-api/codex";
const sse = @import("sse.zig");
const j = @import("../util/json.zig");
const chat = @import("chat.zig");
const responses = @import("responses.zig");
const codex = @import("codex.zig");
const anthropic = @import("anthropic.zig");
const common = @import("common.zig");
const pool = @import("http_pool.zig");
const curl = @import("curl_http.zig");
const Io = std.Io;
const uncanceled: p.Cancellation = .{};

/// Optional provenance for one primary prompt, reset by its owner before the
/// first model round. Children and auxiliary clients never inherit this state.
const AccountDigest = [std.crypto.hash.sha2.Sha256.digest_length]u8;
pub fn accountDigest(account: []const u8) AccountDigest {
    var digest: AccountDigest = undefined;
    std.crypto.hash.sha2.Sha256.hash(account, &digest, .{});
    return digest;
}

pub const CodexTurn = struct {
    first: ?AccountDigest = null,
    mixed: bool = false,
    stopped: bool = false,

    pub fn record(self: *CodexTurn, digest: AccountDigest, finish: p.Finish) void {
        if (self.first) |first| {
            if (!std.mem.eql(u8, &first, &digest)) self.mixed = true;
        } else self.first = digest;
        self.stopped = finish == .stop;
    }

    pub fn proof(self: CodexTurn) ?AccountDigest {
        return if (self.stopped and !self.mixed) self.first else null;
    }
};

/// 模型客户端：持有 API 密钥的 Authorization 头副本与底层 std.http.Client。
/// 同一个 Client 的请求在 worker 中串行化（锁等待也可取消/计入预算）；
/// sink 不得重入同一 Client。deinit 仍须等所有调用及 worker 结束。
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: Io,
    /// 只读引用，调用方需保证其存活时间长于 Client。
    config: *const cfg.Config,
    /// 独立拷贝的 "Bearer <key>"，deinit 时清零后释放，避免密钥残留。
    authorization: []u8,
    codex_source: ?codex_auth.CredentialSource = null,
    codex_turn: ?CodexTurn = null,
    /// 底层 HTTP 客户端，内部连接池随 Client 生命周期存在。
    http: std.http.Client,
    /// Set once cleanupForClose has drained the native pool, so a retained
    /// owner can retry only the unreaped proxy transport.
    http_drained: bool = false,
    /// Guards request ownership and the timestamp, not merely pool traversal.
    request_mutex: Io.Mutex = .init,
    last_request_finish: ?Io.Timestamp = null,
    /// Explicit and system proxy routes use curl's verified CONNECT + target TLS.
    proxy_http: ?curl.Client = null,
    explicit_policy: bool = false,
    https_target: bool = false,
    /// OpenCode routing identity, stable across requests. The application can
    /// replace the local headless fallback with its immutable session ID.
    session_id: ?[32]u8 = null,
    /// Connection-acquisition backoff. Production keeps 200/500ms; focused
    /// tests replace this pair with a short schedule without changing policy.
    retry_delays_ms: ?[2]u32 = .{ 200, 500 },
    /// Optional per-response body budget, before SSE or error JSON decoding.
    response_body_limit: ?u32 = null,

    /// 创建客户端并校验密钥。密钥需非空、长度不超过 16KB，且不含控制字符（防止 HTTP 头注入）。
    pub fn init(allocator: std.mem.Allocator, io: Io, config: *const cfg.Config, key: []const u8) !Client {
        var empty = std.process.Environ.Map.init(allocator);
        defer empty.deinit();
        return initWithEnv(allocator, io, config, key, &empty);
    }

    fn initProxy(a: std.mem.Allocator, io: Io, config: *const cfg.Config, env: *const std.process.Environ.Map) !?curl.Client {
        const url = if (config.proxyFor(config.selected_provider, config.model.name)) |route| try route.url(a) else null;
        defer if (url) |value| a.free(value);
        if (url == null and (config.proxy != null or curl.Client.systemProxy(env, config.provider.base_url) == null)) return null;
        return try curl.Client.initModel(a, io, env, config.provider.base_url, url, config.proxy == null);
    }

    pub fn initWithEnv(allocator: std.mem.Allocator, io: Io, config: *const cfg.Config, key: []const u8, env: *const std.process.Environ.Map) !Client {
        if (isCodexConfig(config) or std.mem.eql(u8, config.provider.base_url, codex_base)) return error.UnsupportedProtocol;
        // 控制字符会破坏 HTTP 头格式，因此在这里拒绝。
        if (key.len == 0 or key.len > 16384) return error.InvalidApiKey;
        for (key) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidApiKey;
        const kind = config.provider.kind orelse cfg.providers.Id.fromUrl(config.provider.base_url);
        const session_id: ?[32]u8 = if (kind != null and kind.?.usesSessionHeader()) blk: {
            var random: [16]u8 = undefined;
            try io.randomSecure(&random);
            break :blk std.fmt.bytesToHex(random, .lower);
        } else null;
        const authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{key});
        errdefer {
            std.crypto.secureZero(u8, authorization);
            allocator.free(authorization);
        }
        const proxy_http = try initProxy(allocator, io, config, env);
        return .{
            .explicit_policy = config.proxy != null,
            .https_target = std.ascii.startsWithIgnoreCase(config.provider.base_url, "https://"),
            .allocator = allocator,
            .io = io,
            .config = config,
            .authorization = authorization,
            .proxy_http = proxy_http,
            .http = .{ .allocator = allocator, .io = io },
            .session_id = session_id,
        };
    }

    pub fn initCodexWithEnv(allocator: std.mem.Allocator, io: Io, config: *const cfg.Config, source: codex_auth.CredentialSource, env: *const std.process.Environ.Map) !Client {
        if (!isCodexConfig(config) or !std.mem.eql(u8, config.provider.base_url, codex_base) or config.model.protocol != .responses) return error.UnsupportedProtocol;
        if (source.acquire_fn == null) return error.MissingCredentialSource;
        const authorization = try allocator.alloc(u8, 0);
        errdefer allocator.free(authorization);
        const proxy_http = try initProxy(allocator, io, config, env);
        return .{ .explicit_policy = config.proxy != null, .https_target = true, .allocator = allocator, .io = io, .config = config, .authorization = authorization, .codex_source = source, .proxy_http = proxy_http, .http = .{ .allocator = allocator, .io = io } };
    }

    /// Independent mutable client for one child Runtime. The frozen parent
    /// authorization, CA/route transport and session identity are copied; the
    /// key is never re-resolved from a filtered command environment.
    pub fn cloneForConfig(self: *const Client, allocator: std.mem.Allocator, io: Io, config: *const cfg.Config) !Client {
        if (self.codex_source != null) {
            if (!isCodexConfig(config) or !std.mem.eql(u8, config.provider.base_url, codex_base) or config.model.protocol != .responses) return error.UnsupportedProtocol;
        } else {
            if (isCodexConfig(config) or std.mem.eql(u8, config.provider.base_url, codex_base)) return error.UnsupportedProtocol;
            // A regular clone copies the actual bearer, not a credential source.
            // Even two aliases on the same host can represent different accounts.
            if (!std.mem.eql(u8, self.config.provider.base_url, config.provider.base_url) or
                !std.mem.eql(u8, self.config.selected_provider orelse "", config.selected_provider orelse ""))
                return error.CredentialRouteChanged;
            if (!std.mem.startsWith(u8, self.authorization, "Bearer ") or self.authorization.len == "Bearer ".len) return error.InvalidApiKey;
        }
        try self.checkProxyRoute(config);
        const authorization = try allocator.dupe(u8, self.authorization);
        errdefer {
            std.crypto.secureZero(u8, authorization);
            allocator.free(authorization);
        }
        const proxy_http: ?curl.Client = if (self.proxy_http) |*transport|
            try transport.cloneRoute(allocator, io)
        else
            null;
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .authorization = authorization,
            .codex_source = self.codex_source,
            .explicit_policy = self.explicit_policy,
            .https_target = self.https_target,
            .proxy_http = proxy_http,
            .http = .{ .allocator = allocator, .io = io },
            .session_id = self.session_id,
        };
    }

    /// Narrow idempotent close for a retained child owner. Drains the native
    /// pool once, then attempts the owned proxy transport and refuses to free
    /// the key while that transport still reports an unreaped child. On error
    /// the caller must retain this value and retry; nothing here is lost.
    pub fn cleanupForClose(self: *Client) error{CleanupFailed}!void {
        if (!self.http_drained) {
            self.http.deinit();
            self.http_drained = true;
        }
        if (self.proxy_http) |*transport| {
            transport.deinit();
            if (transport.unreaped_pid != null) return error.CleanupFailed;
        }
        if (self.authorization.len != 0) {
            std.crypto.secureZero(u8, self.authorization);
            self.allocator.free(self.authorization);
            self.authorization = &.{};
        }
    }

    /// 释放连接池与密钥副本。
    pub fn deinit(self: *Client) void {
        self.http.deinit();
        if (self.proxy_http) |*transport| transport.deinit();
        // 先清零再释放，减少密钥在堆内存中残留的时间。
        std.crypto.secureZero(u8, self.authorization);
        self.allocator.free(self.authorization);
    }

    fn requestHeaders(self: *Client, protocol: p.Protocol, credential: ?*const codex_auth.RequestCredential, buffer: *[8]std.http.Header) ![]const std.http.Header {
        buffer[0] = .{ .name = "accept", .value = "text/event-stream" };
        var count: usize = 1;
        if (credential) |auth| {
            buffer[count] = .{ .name = "chatgpt-account-id", .value = auth.account_id };
            buffer[count + 1] = .{ .name = "originator", .value = "thin" };
            buffer[count + 2] = .{ .name = "OpenAI-Beta", .value = "responses=experimental" };
            count += 3;
            if (self.session_id) |*id| {
                for (id) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return error.InvalidSessionIdentity;
                buffer[count] = .{ .name = "session-id", .value = id };
                buffer[count + 1] = .{ .name = "x-client-request-id", .value = id };
                count += 2;
            }
            return buffer[0..count];
        }
        const kind = self.config.provider.kind orelse cfg.providers.Id.fromUrl(self.config.provider.base_url);
        if (kind != null and kind.?.usesSessionHeader()) {
            const id = if (self.session_id) |*id| id else return error.MissingSessionIdentity;
            for (id) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return error.InvalidSessionIdentity;
            buffer[1] = .{ .name = "x-opencode-session", .value = id };
            count += 1;
        }
        if (protocol == .anthropic) {
            // Reuse the owned, securely wiped key buffer without another copy.
            buffer[count] = .{ .name = "x-api-key", .value = self.authorization["Bearer ".len..] };
            buffer[count + 1] = .{ .name = "anthropic-version", .value = "2023-06-01" };
            count += 2;
        }
        return buffer[0..count];
    }

    /// 返回通用的 p.Model 接口，上层通过 call_fn 调用而不依赖具体实现。
    pub fn model(self: *Client) p.Model {
        return .{ .context = self, .call_fn = invoke };
    }

    /// 执行一次模型请求。在独立的 I/O worker 中完成网络操作，主协程负责轮询取消与超时。
    fn invoke(context: *anyopaque, allocator: std.mem.Allocator, request: p.Request, sink: p.ModelSink) !p.Outcome {
        const self: *Client = @ptrCast(@alignCast(context));
        // A subsequent failed/canceled normal round cannot reuse an earlier
        // stop as proof. Only the caller-owned primary prompt opts into this.
        if (request.purpose == .normal) if (self.codex_turn) |*turn| {
            turn.stopped = false;
        };
        // auto 只能是配置层的占位值，进入 HTTP 层前必须已解析为具体协议。
        if (request.scope.protocol == .auto) return error.UnselectedProtocol;
        // 回放作用域必须与当前连接、模型一致，避免把历史 replay 发送到其他端点。
        if (!std.mem.eql(u8, request.scope.connection, self.config.provider.base_url) or
            !std.mem.eql(u8, request.scope.model, self.config.model.name)) return error.ReplayScopeMismatch;
        try self.checkProxyCleanup();
        try self.checkProxyRoute(self.config);
        // 开始传输前已取消则直接返回，不启动 worker。
        if (request.cancellation) |cancel| if (cancel.isRequested())
            return failure(.canceled, "canceled", null, false);

        // job 与 worker 共享，必须保证 worker 结束后才能让 job 失效。
        const start = Io.Clock.awake.now(self.io);
        var job = Job{ .client = self, .allocator = allocator, .request = request, .sink = sink, .start = start };
        // 网络 I/O 放入并发任务执行，避免阻塞取消与超时检查。
        var future = try Io.concurrent(self.io, perform, .{&job});
        // 无论从哪个分支返回，都要取消并 join worker，保证 job 与 arena 不会被提前释放。
        defer _ = future.cancel(self.io) catch {};

        // 每 5ms 轮询一次 worker 完成标志，同时检查取消与请求超时。
        while (!job.done.load(.acquire)) {
            if (request.cancellation) |cancel| {
                if (cancel.isRequested()) {
                    _ = future.cancel(self.io) catch {};
                    try self.checkProxyCleanup();
                    var outcome = failure(.canceled, "canceled", null, job.observed.load(.acquire));
                    outcome.failure.usage = job.last_usage;
                    return outcome;
                }
            }
            if (start.untilNow(self.io, .awake).toMilliseconds() >= self.config.limits.request_timeout_ms) {
                _ = future.cancel(self.io) catch {};
                try self.checkProxyCleanup();
                var outcome = failure(.timeout, "RequestTimeout", null, job.observed.load(.acquire));
                outcome.failure.usage = job.last_usage;
                return outcome;
            }
            // Cancellable waiting: parent cancellation cancels and joins the I/O
            // worker before its result arena or request data may be released.
            Io.sleep(self.io, .fromMilliseconds(5), .awake) catch |err| {
                _ = future.cancel(self.io) catch {};
                try self.checkProxyCleanup();
                if (err != error.Canceled) return err;
                var outcome = failure(.canceled, "canceled", null, job.observed.load(.acquire));
                outcome.failure.usage = job.last_usage;
                return outcome;
            };
        }

        // worker 已结束，取回结果；OOM 原样上抛，取消与其他错误转换为对应的失败类型。
        var outcome = future.await(self.io) catch |err| switch (err) {
            error.OutOfMemory, error.CleanupFailed => return err,
            error.Canceled => failure(.canceled, "canceled", null, job.observed.load(.acquire)),
            error.RequestTimeout => failure(.timeout, "RequestTimeout", null, job.observed.load(.acquire)),
            else => failure(.transport, @errorName(err), null, job.observed.load(.acquire)),
        };

        // 失败时仍合并 worker 观察到的最新 usage，保证已消耗的 token 可以被统计。
        if (outcome == .failure) {
            common.mergeUsage(&outcome.failure.usage, job.last_usage);
        }
        return job.complete(outcome);
    }

    /// 一次请求在 I/O worker 与主协程之间共享的状态。
    const Job = struct {
        client: *Client,
        allocator: std.mem.Allocator,
        request: p.Request,
        sink: p.ModelSink,
        start: Io.Timestamp,

        /// worker 结束标志，由 perform 返回前设置，主协程据此停止轮询。
        done: std.atomic.Value(bool) = .init(false),
        /// 是否已向调用方发出过内容事件，用于失败结果判断是否产生过可见输出。
        observed: std.atomic.Value(bool) = .init(false),

        // Written by the I/O worker; read only after joining/canceling it.
        last_usage: p.Usage = .{},
        // Exact credential used by this normal request, not the App's selection.
        codex_account: ?AccountDigest = null,

        // One budget, including mutex wait, encoding, connection attempts and
        // backoff. Check in the worker too: completion can race the 5ms poll.
        fn checkBudget(self: *const Job) !void {
            if (self.request.cancellation) |cancel| if (cancel.isRequested()) return error.Canceled;
            if (self.start.untilNow(self.client.io, .awake).toMilliseconds() >= self.client.config.limits.request_timeout_ms)
                return error.RequestTimeout;
        }

        /// A worker can finish between poll ticks, including after child
        /// cleanup. Never publish a late success or discard its paid usage.
        fn complete(self: *const Job, outcome: p.Outcome) p.Outcome {
            self.checkBudget() catch |err| {
                var expired = failure(if (err == error.Canceled) .canceled else .timeout, if (err == error.Canceled) "Model request canceled" else "Model request exceeded its time limit", null, self.observed.load(.acquire));
                expired.failure.usage = self.last_usage;
                common.mergeUsage(&expired.failure.usage, switch (outcome) {
                    .success => |response| response.usage,
                    .failure => |detail| detail.usage,
                });
                return expired;
            };
            if (outcome == .success) if (self.codex_account) |digest| {
                self.client.codex_turn.?.record(digest, outcome.success.finish);
            };
            return outcome;
        }

        /// 由流解析器调用的事件回调：记录最新 usage 快照，并转发给调用方的 sink。
        fn emit(context: ?*anyopaque, event: p.ModelEvent) !void {
            const self: *Job = @ptrCast(@alignCast(context.?));
            switch (event) {
                .usage => |usage| self.last_usage = usage,
                else => self.observed.store(true, .release),
            }
            try self.sink.emit(event);
        }
    };

    /// Configuration is borrowed read-only. If a caller nevertheless replaces
    /// its route, refuse the stale client rather than silently sending direct.
    fn checkProxyRoute(self: *const Client, config: *const cfg.Config) !void {
        if ((config.proxy != null) != self.explicit_policy) return error.ProxyRouteChanged;
        if (!self.explicit_policy) {
            if (std.ascii.startsWithIgnoreCase(config.provider.base_url, "https://") != self.https_target) return error.ProxyRouteChanged;
            return;
        }
        const route = config.proxyFor(config.selected_provider, config.model.name);
        if (route) |selected| {
            const transport = if (self.proxy_http) |*t| t else return error.ProxyRouteChanged;
            const actual = transport.proxy_url orelse return error.ProxyRouteChanged;
            const expected = try selected.url(self.allocator);
            defer self.allocator.free(expected);
            if (!std.mem.eql(u8, expected, actual)) return error.ProxyRouteChanged;
        } else if (self.proxy_http != null) return error.ProxyRouteChanged;
    }

    fn checkProxyCleanup(self: *const Client) !void {
        if (self.proxy_http) |*transport| if (transport.poisoned) return error.CleanupFailed;
    }

    const ProxyBody = struct {
        job: *Job,
        codec: p.WireCodec,
        decoder: *sse.Decoder,
        allocator: std.mem.Allocator,
        error_body: std.ArrayList(u8) = .empty,
        head: ?curl.StreamHead = null,

        fn check(raw: *anyopaque) !void {
            const self: *ProxyBody = @ptrCast(@alignCast(raw));
            try self.job.checkBudget();
        }

        fn write(raw: *anyopaque, head: curl.StreamHead, bytes: []const u8) !void {
            const self: *ProxyBody = @ptrCast(@alignCast(raw));
            try self.job.checkBudget();
            self.head = head;
            if (head.status != 200) {
                return self.error_body.appendSlice(self.allocator, bytes);
            }
            if (!head.acceptsStream(self.codec)) return error.ExpectedSse;
            self.decoder.feed(bytes) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => return error.InvalidModelEvent,
            };
        }
    };

    fn performProxy(job: *Job, transport: *curl.Client, a: std.mem.Allocator, codec: p.WireCodec, wire_proto: p.Protocol, address: []const u8, payload: []const u8, credential: ?*const codex_auth.RequestCredential, authorization: []const u8) !p.Outcome {
        try job.checkBudget();
        try job.client.checkProxyCleanup();
        var header_buffer: [8]std.http.Header = undefined;
        const extra = try job.client.requestHeaders(wire_proto, credential, &header_buffer);
        var headers: [9]std.http.Header = undefined;
        @memcpy(headers[0..extra.len], extra);
        var count = extra.len;
        if (job.request.scope.protocol != .anthropic) {
            headers[count] = .{ .name = "authorization", .value = authorization };
            count += 1;
        }
        var stream: Stream = switch (codec) {
            .chat => .{ .chat = chat.Stream.init(job.allocator, job.request.scope, .{ .context = job, .emit_fn = Job.emit }) },
            .responses, .codex_responses => .{ .responses = responses.Stream.init(job.allocator, job.request.scope, .{ .context = job, .emit_fn = Job.emit }) },
            .anthropic => .{ .anthropic = anthropic.Stream.init(job.allocator, job.request.scope, .{ .context = job, .emit_fn = Job.emit }) },
        };
        var decoder = sse.Decoder.init(job.client.allocator, null, .{ .context = &stream, .emit_fn = Stream.feed });
        defer decoder.deinit();
        var body: ProxyBody = .{ .job = job, .codec = codec, .decoder = &decoder, .allocator = a };
        const remaining: u32 = @intCast(@max(1, @as(i64, job.client.config.limits.request_timeout_ms) - job.start.untilNow(job.client.io, .awake).toMilliseconds()));
        const head = transport.streamPost(a, address, headers[0..count], payload, @max(1, remaining), job.client.response_body_limit, .{ .context = &body, .write_fn = ProxyBody.write, .check_fn = ProxyBody.check }, job.request.cancellation orelse &uncanceled) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.CleanupFailed, error.RequestTimeout => return err,
            error.Timeout => return error.RequestTimeout,
            error.InvalidHttpHead, error.ExpectedSse, error.InvalidModelEvent, error.CurlResponseTooLarge => return failure(.protocol, @errorName(err), if (body.head) |h| h.status else null, stream.observed()),
            else => return failure(.transport, @errorName(err), if (body.head) |h| h.status else null, stream.observed()),
        };
        if (head.status != 200) return classifyHttpError(job.allocator, head.status, body.error_body.items);
        if (!head.acceptsStream(codec)) return failure(.protocol, "response was not text/event-stream", head.status, false);
        decoder.finish() catch |err| return failure(.protocol, @errorName(err), head.status, stream.observed());
        return stream.finish() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => failure(.protocol, @errorName(err), head.status, stream.observed()),
        };
    }

    /// Retry acquisition only. std 0.17 request() validates URI/CA and
    /// acquires TCP/TLS (or a pooled connection), but sends no model headers
    /// or body. Never extend this boundary to sendBodyComplete/receiveHead.
    /// HostName.connect may try multiple resolved addresses within one call;
    /// this caps acquisition rounds, not the resolver's address fan-out.
    fn acquireRequest(job: *Job, uri: std.Uri, options: std.http.Client.RequestOptions) !std.http.Client.Request {
        const delays_ms = job.client.retry_delays_ms;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            try job.checkBudget();
            return job.client.http.request(.POST, uri, options) catch |err| {
                const delays = delays_ms orelse return err;
                if (attempt == delays.len or !transientConnectError(err)) return err;
                // Same cancellable worker Io and original invoke deadline.
                // Cancellation joins this sleep before any request data dies.
                try Io.sleep(job.client.io, .fromMilliseconds(delays[attempt]), .awake);
                continue;
            };
        }
    }

    /// 在 I/O worker 中执行完整请求：编码、发送、读取 HTTP 响应，并解析 SSE 流。
    fn perform(job: *Job) !p.Outcome {
        // 无论成功失败都要标记完成，否则主协程会一直轮询。
        defer job.done.store(true, .release);
        const self = job.client;
        try self.request_mutex.lock(self.io);
        defer self.request_mutex.unlock(self.io);
        // 请求体、URL 等临时数据放在 scratch arena 中，函数返回时一并释放。
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const protocol = job.request.scope.protocol;
        const expected_codec = try cfg.wireCodec(job.client.config.*, protocol);
        if (job.request.wire != null and job.request.codec == null) return error.IncompatibleModelProtocol;
        const codec = job.request.codec orelse expected_codec;
        if (codec != expected_codec) return error.IncompatibleModelProtocol;
        const wire_proto: p.Protocol = switch (codec) {
            .chat => .chat,
            .responses, .codex_responses => .responses,
            .anthropic => .anthropic,
        };
        if (wire_proto != protocol) return error.IncompatibleModelProtocol;
        try job.checkBudget();
        var credential: ?codex_auth.RequestCredential = null;
        defer if (credential) |*auth| auth.deinit(self.allocator);
        var auth_owned: ?[]u8 = null;
        defer if (auth_owned) |auth| {
            std.crypto.secureZero(u8, auth);
            self.allocator.free(auth);
        };
        if (self.codex_source) |source| {
            if (!isCodexConfig(self.config) or !std.mem.eql(u8, self.config.provider.base_url, codex_base) or protocol != .responses) return error.UnsupportedProtocol;
            const remaining = @as(i64, self.config.limits.request_timeout_ms) - job.start.untilNow(self.io, .awake).toMilliseconds();
            if (remaining <= 0) return error.RequestTimeout;
            credential = try source.acquire(self.allocator, self.config.selected_provider orelse return error.MissingProviderAlias, job.request.cancellation, @intCast(remaining));
            try job.checkBudget();
            try validateHeaderValue(credential.?.access_token);
            try validateHeaderValue(credential.?.account_id);
            if (self.codex_turn != null and job.request.purpose == .normal)
                job.codex_account = accountDigest(credential.?.account_id);
            auth_owned = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{credential.?.access_token});
        } else if (isCodexConfig(self.config) or std.mem.eql(u8, self.config.provider.base_url, codex_base)) return error.UnsupportedProtocol;
        const authorization = auth_owned orelse self.authorization;

        // 按已解析的 wire codec 选择编码器。Codex 是 Responses 的内部变体，
        // 不再根据 credential 是否存在猜测 body。
        const payload = if (job.request.wire) |wire| wire else switch (codec) {
            .chat => try chat.encode(a, job.request),
            .responses => try responses.encode(a, job.request),
            .codex_responses => try codex.encode(a, job.request),
            .anthropic => try anthropic.encode(a, job.request),
        };

        // 去掉 base_url 结尾的斜杠，再拼接各协议固定的端点路径。
        const address = try requestAddress(a, self.config.provider.base_url, wire_proto);

        if (self.proxy_http) |*transport| return performProxy(job, transport, a, codec, wire_proto, address, payload, if (credential) |*auth| auth else null, authorization);

        // Before acquiring a socket, drop expired/closed/unread idle connections.
        // This sends nothing and never retries a POST. boot includes suspend time.
        try pool.prune(&self.http, self.last_request_finish, Io.Clock.boot.now(self.io));

        // 禁止自动跟随重定向（否则 Authorization 头可能被发送到其他主机）；要求不压缩，便于逐块解析 SSE。
        var header_buffer: [8]std.http.Header = undefined;
        const headers = try self.requestHeaders(protocol, if (credential) |*auth| auth else null, &header_buffer);
        const uri = try std.Uri.parse(address);
        var request = try acquireRequest(job, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = if (protocol == .anthropic) .omit else .{ .override = authorization },
                .user_agent = .{ .override = "thin" },
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers,
        });
        defer {
            request.deinit(); // Release/destroy socket before recording idle time.
            self.last_request_finish = Io.Clock.boot.now(self.io);
        }

        // 请求体已完整编码，使用固定 Content-Length 而不是分块传输。
        request.transfer_encoding = .{ .content_length = payload.len };
        // The encoder allocated an independent mutable buffer; TLS may modify it.
        try job.checkBudget();
        try request.sendBodyComplete(payload);

        // receiveHead 解析响应头所需的缓冲区（重定向已禁用，只用于读取响应头）。
        var redirect: [1024]u8 = undefined;
        var response = try request.receiveHead(&redirect);
        const status: u16 = @backingInt(response.head.status);
        var remaining: ?usize = if (self.response_body_limit) |limit| limit else null;
        if (remaining) |limit| if (response.head.content_length) |declared| {
            if (declared > limit) return failure(.protocol, "ResponseBodyTooLarge", status, false);
        };
        const content_type = response.head.content_type orelse "";
        // Content-Type 可能带有 charset 等参数，只比较主类型 text/event-stream。
        var types = std.mem.splitScalar(u8, content_type, ';');
        const is_sse = std.ascii.eqlIgnoreCase(std.mem.trim(u8, types.first(), " \t"), "text/event-stream");
        // Classify before reader() invalidates the head's borrowed strings.
        const stream_head: curl.StreamHead = .{ .status = status, .is_sse = is_sse, .missing_type = response.head.content_type == null };
        if (status == 200 and !stream_head.acceptsStream(codec))
            return failure(.protocol, "unexpected content-type", status, false);
        // 响应体读取缓冲区（8KB）。
        var transfer: [8192]u8 = undefined;
        const reader = response.reader(&transfer);

        var error_body: std.ArrayList(u8) = .empty; // scratch arena; only used for non-200 replies

        // 根据协议创建对应的流解析器，解析器的事件通过 sink 转发出去。
        const sink = p.ModelSink{ .context = job, .emit_fn = Job.emit };
        var stream: Stream = switch (codec) {
            .chat => .{ .chat = chat.Stream.init(job.allocator, job.request.scope, sink) },
            .responses, .codex_responses => .{ .responses = responses.Stream.init(job.allocator, job.request.scope, sink) },
            .anthropic => .{ .anthropic = anthropic.Stream.init(job.allocator, job.request.scope, sink) },
        };

        var decoder = sse.Decoder.init(self.allocator, null, .{
            .context = &stream,
            .emit_fn = Stream.feed,
        });
        defer decoder.deinit();

        var buffer: [8192]u8 = undefined;
        while (true) {
            // readVec copies an existing buffered prefix, then can block in
            // another socket read before returning it. Deliver that prefix
            // first, notably for EOF-delimited SSE coalesced with the headers.
            // One probe byte distinguishes a body exactly at the limit from overflow.
            const size = if (remaining) |left| @min(buffer.len, left +| 1) else buffer.len;
            const n = readAvailable(reader, buffer[0..size]) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return failure(if (status == 200) .transport else if (status >= 500) .server else .protocol, @errorName(err), status, stream.observed()),
            };
            // 0 字节只表示暂时没有数据，不是 EOF。
            if (n == 0) continue;
            if (remaining) |*left| {
                if (n > left.*) return failure(.protocol, "ResponseBodyTooLarge", status, stream.observed());
                left.* -= n;
            }
            if (status != 200) {
                error_body.appendSlice(a, buffer[0..n]) catch |err| return failure(if (status >= 500) .server else .protocol, @errorName(err), status, false);
                continue;
            }
            // 解析错误（格式错误、事件过大）映射为协议错误；OOM 与取消原样上抛。
            decoder.feed(buffer[0..n]) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => return failure(.protocol, @errorName(err), status, stream.observed()),
            };
        }

        // 连接在正文未读完时断开，视为传输错误。
        switch (request.reader.state) {
            .body_remaining_content_length, .body_remaining_chunk_len => return failure(.transport, @tagName(request.reader.state), status, stream.observed()),
            else => {},
        }

        if (status != 200) return classifyHttpError(job.allocator, status, error_body.items);

        // 流结束时若仍有未完成的 SSE 事件，说明响应被截断。
        decoder.finish() catch |err| return failure(.protocol, @errorName(err), status, stream.observed());

        // 由协议流决定最终成功或失败（例如缺少 finish_reason 时失败）。
        return stream.finish() catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => failure(.protocol, @errorName(err), status, stream.observed()),
        };
    }
};

fn isCodexConfig(config: *const cfg.Config) bool {
    const kind = config.provider.kind orelse return false;
    return std.mem.eql(u8, @tagName(kind), "openai_codex");
}

fn validateHeaderValue(value: []const u8) !void {
    if (value.len == 0 or value.len > 16384) return error.InvalidCredential;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidCredential;
}

/// Never hold already-buffered SSE bytes hostage to the next socket read.
fn readAvailable(reader: *Io.Reader, destination: []u8) Io.Reader.Error!usize {
    std.debug.assert(destination.len != 0);
    const pending = reader.buffered();
    if (pending.len != 0) {
        const n = @min(pending.len, destination.len);
        @memcpy(destination[0..n], pending[0..n]);
        reader.toss(n);
        return n;
    }
    var vectors = [_][]u8{destination};
    return reader.readVec(&vectors);
}

/// Deliberate allowlist from Zig 0.17 HostName.ConnectError. DNS
/// NameServerFailure is ambiguous (no temporary/permanent distinction), and
/// TLS rejects collapse into TlsInitializationFailed: neither is safe to guess.
fn transientConnectError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused, error.ConnectionResetByPeer, error.NetworkUnreachable, error.HostUnreachable, error.NetworkDown => true,
        else => false,
    };
}

/// Keep persisted connection identity stable. Go uses its documented inference
/// routes; custom endpoints are never rewritten by provider hint or model ID.
fn requestAddress(a: std.mem.Allocator, base_url: []const u8, protocol: p.Protocol) ![]u8 {
    const normalized = std.mem.trimEnd(u8, base_url, "/");
    const base = blk: {
        if (cfg.providers.Id.fromUrl(normalized)) |id| switch (id) {
            .opencode_go => break :blk "https://opencode.ai/inference/go/v1",
            .opencode_zen => if (protocol == .anthropic) {
                break :blk "https://opencode.ai/inference/v1";
            },
            else => {},
        };
        break :blk normalized;
    };
    const suffix = switch (protocol) {
        .chat => "/chat/completions",
        .responses => "/responses",
        .anthropic => "/messages",
        .auto => return error.UnselectedProtocol,
    };
    return std.fmt.allocPrint(a, "{s}{s}", .{ base, suffix });
}

/// 按协议分派的流解析器，对外提供统一的 feed / finish / observed 接口。
const Stream = union(enum) {
    chat: chat.Stream,
    responses: responses.Stream,
    anthropic: anthropic.Stream,

    /// SSE 解码器的回调入口，通过 inline else 分派到当前协议的实现。
    fn feed(context: *anyopaque, event: []const u8, data: []const u8) !void {
        const self: *Stream = @ptrCast(@alignCast(context));
        switch (self.*) {
            inline else => |*s| try s.feed(event, data),
        }
    }
    /// 结束当前协议的流并生成最终结果。
    fn finish(self: *Stream) !p.Outcome {
        return switch (self.*) {
            inline else => |*s| try s.finish(),
        };
    }
    /// 是否已观察到内容或工具调用增量。
    fn observed(self: *const Stream) bool {
        return switch (self.*) {
            inline else => |*s| s.observedContent(),
        };
    }
};

/// 构造失败结果。message 是给用户排查用的原始失败原因（提供方原文或本地错误名），
/// 由调用方保证已做显示清洗与长度限制；这里不做分类翻译。
fn failure(kind: p.FailureKind, message: []const u8, status: ?u16, observed: bool) p.Outcome {
    return .{ .failure = .{ .kind = kind, .message = message, .http_status = status, .observed_content = observed } };
}

/// 把非 200 的响应体转换为失败结果，同时尽量保留错误响应中携带的 usage 与原始 JSON。
pub fn classifyHttpError(allocator: std.mem.Allocator, status: u16, bytes: []const u8) p.Outcome {
    // 响应体不是合法 JSON 时按 null 处理，仍然可以依据 HTTP 状态码分类。
    const value = common.parse(allocator, bytes) catch .null;
    const detail = j.get(value, "error") orelse .null;
    var outcome = classifyFields(status, detail);
    // 展示用原始原因：提供方自己的错误文本，拿不到就保留 body 首行；不翻译、不遮盖。
    outcome.failure.message = common.rawText(allocator, bytes, common.raw_max) orelse "empty error response body";

    // usage 可能位于顶层或 error 对象内；根据字段名判断是 Chat 还是 Responses 格式。
    if (j.get(value, "usage") orelse j.get(detail, "usage")) |usage| {
        if (usage == .object) {
            const is_responses = j.get(usage, "input_tokens") != null or j.get(usage, "output_tokens") != null or
                j.get(usage, "input_tokens_details") != null or j.get(usage, "output_tokens_details") != null;
            outcome.failure.usage = common.usage(usage, is_responses);
            outcome.failure.raw_usage_json = j.encode(allocator, usage) catch null;
        }
    }
    return outcome;
}

/// 依据 HTTP 状态码、error.code 与 error.param 判定失败类型。
fn classifyFields(status: u16, detail: j.Value) p.Outcome {
    const code = j.string(j.get(detail, "code")) orelse "";
    const param = j.string(j.get(detail, "param"));

    // param 缺失，或指向 endpoint/protocol，才视为端点协议相关的错误。
    const endpoint_param = param == null or std.mem.eql(u8, param.?, "endpoint") or std.mem.eql(u8, param.?, "protocol");

    // 只有服务端明确声明不支持该协议时，才返回 unsupported_protocol 以允许降级。
    if ((status == 400 or status == 404 or status == 405) and endpoint_param and
        (std.mem.eql(u8, code, "unsupported_protocol") or std.mem.eql(u8, code, "unsupported_endpoint")))
        return failure(.unsupported_protocol, "", status, false);

    // Never infer fallback from arbitrary error prose or a generic HTTP status.
    if (status == 401 or status == 403) return failure(.authentication, "", status, false);
    if (status == 429) return failure(.rate_limit, "", status, false);
    if (status >= 500) return failure(.server, "", status, false);
    if (std.mem.eql(u8, code, "context_length_exceeded")) return failure(.context_limit, "", status, false);
    if (std.mem.eql(u8, code, "model_not_found")) return failure(.model, "", status, false);
    return failure(.invalid_argument, "", status, false);
}

// 验证：只有端点明确给出不支持协议的证据时才允许自动降级；错误文本不得回显密钥。
