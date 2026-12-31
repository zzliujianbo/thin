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
const libcurl = @import("libcurl_transport.zig");
const http_pool = @import("http_pool.zig");
const curl = @import("curl_http.zig");
const Io = std.Io;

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

/// 模型客户端：独立持有凭据、冻结的路由和惰性初始化的 libcurl transport。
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
    transport: libcurl.Client = .{},
    request_mutex: Io.Mutex = .init,
    /// Only the serialized worker touches the live pool or its boot-clock age.
    last_request_finish: ?Io.Timestamp = null,
    last_requested_tools: bool = false,
    /// Privately owned; child clients clone bytes, not handles or process env.
    route: libcurl.Route = .{},
    explicit_policy: bool = false,
    https_target: bool = false,
    /// OpenCode routing identity, stable across requests. The application can
    /// replace the local headless fallback with its immutable session ID.
    session_id: ?[32]u8 = null,
    /// Borrowed connection-acquisition schedule. Each delay permits one pre-send retry.
    retry_delays_ms: []const u32 = &p.RetryProgress.delays_ms,
    /// Optional per-response body budget, before SSE or error JSON decoding.
    response_body_limit: ?u32 = null,

    /// 创建客户端并校验密钥。密钥需非空、长度不超过 16KB，且不含控制字符（防止 HTTP 头注入）。
    pub fn init(allocator: std.mem.Allocator, io: Io, config: *const cfg.Config, key: []const u8) !Client {
        var empty = std.process.Environ.Map.init(allocator);
        defer empty.deinit();
        return initWithEnv(allocator, io, config, key, &empty);
    }

    fn initRoute(a: std.mem.Allocator, config: *const cfg.Config, env: *const std.process.Environ.Map) !libcurl.Route {
        const url = if (config.proxyFor(config.selected_provider, config.model.name)) |route| try route.url(a) else null;
        defer if (url) |value| a.free(value);
        return curl.selectRoute(a, env, config.provider.base_url, url, config.proxy == null);
    }

    pub fn initWithEnv(allocator: std.mem.Allocator, io: Io, config: *const cfg.Config, key: []const u8, env: *const std.process.Environ.Map) !Client {
        if (isCodexConfig(config) or std.mem.eql(u8, config.provider.base_url, codex_base)) return error.UnsupportedProtocol;
        // 控制字符会破坏 HTTP 头格式，因此在这里拒绝。
        if (!cfg.validApiKey(key)) return error.InvalidApiKey;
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
        return .{
            .route = try initRoute(allocator, config, env),
            .explicit_policy = config.proxy != null,
            .https_target = std.ascii.startsWithIgnoreCase(config.provider.base_url, "https://"),
            .allocator = allocator,
            .io = io,
            .config = config,
            .authorization = authorization,
            .session_id = session_id,
        };
    }

    pub fn initCodexWithEnv(allocator: std.mem.Allocator, io: Io, config: *const cfg.Config, source: codex_auth.CredentialSource, env: *const std.process.Environ.Map) !Client {
        if (!isCodexConfig(config) or !std.mem.eql(u8, config.provider.base_url, codex_base) or config.model.protocol != .responses) return error.UnsupportedProtocol;
        if (source.acquire_fn == null) return error.MissingCredentialSource;
        const authorization = try allocator.alloc(u8, 0);
        errdefer allocator.free(authorization);
        return .{ .explicit_policy = config.proxy != null, .https_target = true, .allocator = allocator, .io = io, .config = config, .authorization = authorization, .codex_source = source, .route = try initRoute(allocator, config, env) };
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
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .authorization = authorization,
            .codex_source = self.codex_source,
            .explicit_policy = self.explicit_policy,
            .https_target = self.https_target,
            .route = try curl.copyRoute(allocator, self.route),
            .session_id = self.session_id,
        };
    }

    /// Call only after all workers have joined.
    pub fn deinit(self: *Client) void {
        self.disconnect();
    }

    /// Idle owner only. A signed-out session keeps its history and model
    /// interface, but neither the HTTP pool nor a usable credential source.
    pub fn disconnect(self: *Client) void {
        self.transport.deinit();
        curl.freeRoute(self.allocator, &self.route);
        std.crypto.secureZero(u8, self.authorization);
        self.allocator.free(self.authorization);
        self.authorization = &.{};
        self.codex_source = null;
        self.codex_turn = null;
    }

    pub fn hasCredentials(self: *const Client) bool {
        return self.authorization.len != 0 or self.codex_source != null;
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
        if (!self.hasCredentials()) return error.ApiKeyNotFound;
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
        try self.checkProxyRoute(self.config);
        var job = Job{ .client = self, .allocator = allocator, .request = request, .sink = sink, .start = Io.Clock.awake.now(self.io) };
        job.checkBudget() catch |err| return job.failed(err);
        var future = try Io.concurrent(self.io, perform, .{&job});
        while (!job.done.load(.acquire)) {
            job.checkBudget() catch |err| return job.stopAndJoin(&future, err);
            Io.sleep(self.io, .fromMilliseconds(5), .awake) catch |err| return job.stopAndJoin(&future, err);
        }
        const outcome = future.await(self.io) catch |err| switch (err) {
            error.OutOfMemory, error.CleanupFailed, error.NoRetryAvailable => return err,
            else => job.failed(err),
        };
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
        facts: p.TransportDiagnostic = .{},
        exhausted_pre_send: ?p.PreSendFailure = null,
        // Worker-owned until joined. Keep the stage on error (including an
        // interrupted acquisition); clear it before encoding or inference I/O.
        obtaining_credentials: bool = false,
        // A canceled Zig Io future alone cannot interrupt a libcurl poll.
        // The adapter calls the sink's budget check between bounded polls.
        stop: std.atomic.Value(bool) = .init(false),
        // Exact credential used by this normal request, not the App's selection.
        codex_account: ?AccountDigest = null,

        // One budget, including mutex wait, encoding, connection attempts and
        // backoff. Check in the worker too: completion can race the 5ms poll.
        fn checkBudget(self: *const Job) !void {
            if (self.stop.load(.acquire)) return error.Canceled;
            if (self.request.cancellation) |cancel| if (cancel.isRequested()) return error.Canceled;
            if (self.start.untilNow(self.client.io, .awake).toMilliseconds() >= self.client.config.limits.request_timeout_ms)
                return error.RequestTimeout;
        }

        fn failureFacts(self: *const Job) p.TransportDiagnostic {
            var facts = self.facts;
            facts.route_policy = if (self.client.route.proxy_url == null) .direct else if (self.client.explicit_policy) .explicit_proxy else .system_proxy;
            facts.request_timeout_ms = self.client.config.limits.request_timeout_ms;
            facts.request_elapsed_ms = @intCast(@max(0, self.start.untilNow(self.client.io, .awake).toMilliseconds()));
            return facts;
        }

        fn failed(self: *const Job, err: anyerror) p.Outcome {
            const kind: p.FailureKind = switch (err) {
                error.Canceled => .canceled,
                error.RequestTimeout, error.Timeout, error.PreSendTimeout => .timeout,
                error.CodexCredentialMissing, error.InvalidCodexCredential, error.InvalidCodexAccount, error.OAuthReauthenticationRequired, error.InvalidCredential => if (self.obtaining_credentials) .authentication else .transport,
                else => .transport,
            };
            const message = if (self.obtaining_credentials and err != error.Canceled)
                std.fmt.allocPrint(self.allocator, "Obtaining Codex credentials: {s}", .{@errorName(err)}) catch @errorName(err)
            else
                transportMessage(self.allocator, err, self.facts);
            var result = failure(kind, message, self.facts.http_status, self.observed.load(.acquire));
            result.failure.transport_diagnostic = self.failureFacts();
            result.failure.usage = self.last_usage;
            return result;
        }

        fn stopped(self: *const Job, reason: anyerror, joined: ?p.Outcome) p.Outcome {
            var result = self.failed(reason);
            if (joined) |outcome| common.mergeUsage(&result.failure.usage, switch (outcome) {
                .success => |response| response.usage,
                .failure => |detail| detail.usage,
            });
            return result;
        }

        fn stopAndJoin(self: *Job, future: anytype, reason: anyerror) p.Outcome {
            self.stop.store(true, .release);
            const joined = future.cancel(self.client.io) catch null;
            return self.stopped(reason, joined);
        }

        /// A worker can finish between poll ticks. Never publish a late success
        /// or lose its usage; do not read worker diagnostics until after join.
        fn complete(self: *const Job, outcome: p.Outcome) p.Outcome {
            self.checkBudget() catch |err| return self.stopped(err, outcome);
            if (outcome == .failure) {
                var result = outcome;
                common.mergeUsage(&result.failure.usage, self.last_usage);
                result.failure.transport_diagnostic = self.failureFacts();
                result.failure.exhausted_pre_send = self.exhausted_pre_send;
                if (self.exhausted_pre_send != null) result.failure.retry_account = self.codex_account;
                return result;
            }
            if (self.codex_account) |digest| if (self.client.codex_turn) |*turn| turn.record(digest, outcome.success.finish);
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
            const actual = self.route.proxy_url orelse return error.ProxyRouteChanged;
            const expected = try selected.url(self.allocator);
            defer self.allocator.free(expected);
            if (!std.mem.eql(u8, expected, actual)) return error.ProxyRouteChanged;
        } else if (self.route.proxy_url != null) return error.ProxyRouteChanged;
    }

    const ResponseBody = struct {
        job: *Job,
        codec: p.WireCodec,
        decoder: *sse.Decoder,
        allocator: std.mem.Allocator,
        error_body: std.ArrayList(u8) = .empty,
        decode_error: ?anyerror = null,

        fn check(raw: *anyopaque) !void {
            const self: *ResponseBody = @ptrCast(@alignCast(raw));
            try self.job.checkBudget();
        }

        fn write(raw: *anyopaque, head: curl.StreamHead, bytes: []const u8) !void {
            const self: *ResponseBody = @ptrCast(@alignCast(raw));
            try self.job.checkBudget();
            if (head.status != 200) {
                return self.error_body.appendSlice(self.allocator, bytes);
            }
            if (!head.acceptsStream(self.codec)) return error.ExpectedSse;
            self.decoder.feed(bytes) catch |err| {
                self.decode_error = err;
                return err;
            };
        }
    };

    fn post(job: *Job, a: std.mem.Allocator, codec: p.WireCodec, wire_proto: p.Protocol, address: []const u8, payload: []const u8, credential: ?*const codex_auth.RequestCredential, authorization: []const u8) !p.Outcome {
        var headers: [8]std.http.Header = undefined;
        var count = (try job.client.requestHeaders(wire_proto, credential, &headers)).len;
        if (job.request.scope.protocol != .anthropic) {
            headers[count] = .{ .name = "authorization", .value = authorization };
            count += 1;
        }
        // Borrow only this request's live material (including a rotated Codex
        // token); neither returned diagnostics nor the stream retain it.
        const secrets = requestSecrets(authorization, credential);
        const error_policy: common.ErrorText = .{ .secrets = &secrets };
        const events: p.ModelSink = .{ .context = job, .emit_fn = Job.emit };
        var stream: Stream = switch (codec) {
            .chat => .{ .chat = chat.Stream.init(job.allocator, job.request.scope, events) },
            .responses, .codex_responses => .{ .responses = responses.Stream.init(job.allocator, job.request.scope, events) },
            .anthropic => .{ .anthropic = anthropic.Stream.init(job.allocator, job.request.scope, events) },
        };
        switch (stream) {
            inline else => |*codec_stream| codec_stream.error_policy = error_policy,
        }
        var decoder = sse.Decoder.init(job.client.allocator, null, .{ .context = &stream, .emit_fn = Stream.feed });
        defer decoder.deinit();
        var body: ResponseBody = .{ .job = job, .codec = codec, .decoder = &decoder, .allocator = a };
        const sink: curl.BodySink = .{ .context = &body, .write_fn = ResponseBody.write, .check_fn = ResponseBody.check };
        const head = send(job, a, address, headers[0..count], payload, sink) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.RequestTimeout, error.Timeout, error.PreSendTimeout => return err,
            error.CurlResponseTooLarge => return failure(.protocol, "ResponseBodyTooLarge", job.facts.http_status, stream.observed()),
            error.InvalidHttpHead, error.ExpectedSse => return failure(.protocol, @errorName(err), job.facts.http_status, stream.observed()),
            else => return if (body.decode_error) |cause|
                failure(.protocol, @errorName(cause), job.facts.http_status, stream.observed())
            else
                failure(.transport, transportMessage(job.allocator, err, job.facts), job.facts.http_status, stream.observed()),
        };
        if (head.status != 200) {
            const provider = job.client.config.provider.kind orelse cfg.providers.Id.fromUrl(job.request.scope.connection);
            return classifyProviderError(job.allocator, head.status, body.error_body.items, error_policy, provider);
        }
        if (!head.acceptsStream(codec)) return failure(.protocol, "response was not text/event-stream", head.status, false);
        // EOF can end a successful HTTP transfer before the final SSE event.
        // Parser and sink errors during feed above remain protocol failures.
        decoder.finish() catch |err| return failure(if (err == error.IncompleteSseEvent) .transport else .protocol, @errorName(err), head.status, stream.observed());
        const outcome = stream.finish() catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.TruncatedStream => failure(.transport, @errorName(err), head.status, stream.observed()),
            error.InvalidToolArguments => blk: {
                if (stream == .chat) if (stream.chat.argument_failure) |message| {
                    var rejected = failure(.protocol, message, head.status, stream.observed());
                    rejected.failure.invalid_tool_arguments = true;
                    break :blk rejected;
                };
                break :blk failure(.protocol, @errorName(err), head.status, stream.observed());
            },
            else => failure(.protocol, @errorName(err), head.status, stream.observed()),
        };
        return guardFailureUsage(outcome, error_policy);
    }

    /// Only the adapter can prove a transient connect failure or timeout
    /// before admission. No HTTP status, elapsed time or empty body grants a retry.
    fn send(job: *Job, a: std.mem.Allocator, address: []const u8, headers: []const std.http.Header, payload: []const u8, sink: curl.BodySink) !curl.StreamHead {
        const client = job.client;
        var attempt: u8 = 1;
        while (true) : (attempt += 1) {
            try job.checkBudget();
            const idle_ms = http_pool.idleMs(client.last_request_finish, Io.Clock.boot.now(client.io));
            if (http_pool.expired(idle_ms, client.last_requested_tools)) client.transport.deinit();
            const left = @as(i64, client.config.limits.request_timeout_ms) - job.start.untilNow(client.io, .awake).toMilliseconds();
            if (left <= 0) return error.RequestTimeout;
            // Preserve only this attempt's evidence, also on error/interrupt.
            job.facts = .{ .attempts = attempt };
            const result = client.transport.streamPost(a, address, headers, payload, @intCast(left), client.response_body_limit, sink, client.route, &job.facts);
            job.facts.pool_idle_ms = idle_ms;
            if (job.facts.request_admitted) client.last_request_finish = Io.Clock.boot.now(client.io);
            return result catch |err| {
                const delays = client.retry_delays_ms;
                if (delays.len == 0) return err;
                const safe_failure: p.PreSendFailure = switch (err) {
                    error.PreSendConnect => .pre_connect,
                    error.PreSendTimeout => .pre_timeout,
                    else => return err,
                };
                if (job.facts.request_admitted or job.facts.response_head_seen or job.facts.response_body_seen) return err;
                if (attempt > @min(delays.len, p.RetryProgress.max_retries)) {
                    job.exhausted_pre_send = safe_failure;
                    return err;
                }
                try job.checkBudget();
                const delay_ms = delays[attempt - 1];
                if (job.sink.retry_progress) |listener| listener.notify(listener.context, .{ .ordinal = attempt, .delay_ms = delay_ms });
                try Io.sleep(client.io, .fromMilliseconds(delay_ms), .awake);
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
            job.obtaining_credentials = true;
            credential = try source.acquire(self.allocator, self.config.selected_provider orelse return error.MissingProviderAlias, job.request.cancellation, @intCast(remaining));
            try job.checkBudget();
            try validateHeaderValue(credential.?.access_token);
            try validateHeaderValue(credential.?.account_id);
            job.obtaining_credentials = false;
            if (job.request.purpose == .normal) job.codex_account = accountDigest(credential.?.account_id);
            auth_owned = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{credential.?.access_token});
        } else if (isCodexConfig(self.config) or std.mem.eql(u8, self.config.provider.base_url, codex_base)) return error.UnsupportedProtocol;
        if (job.request.retry_account) |expected| {
            const acquired = job.codex_account orelse return error.NoRetryAvailable;
            if (!std.mem.eql(u8, &expected, &acquired)) return error.NoRetryAvailable;
        }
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

        const outcome = try post(job, a, codec, wire_proto, address, payload, if (credential) |*auth| auth else null, authorization);
        // Keep the idle policy tied to the last admitted transfer. A local
        // failure before admission may leave its connection in the pool.
        if (job.facts.request_admitted)
            self.last_requested_tools = outcome == .success and outcome.success.finish == .tool_calls;
        return outcome;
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

// Describe only transfer errors. Parser/sink/cancellation reasons take
// precedence over the secondary libcurl error caused by aborting a callback.
fn transportMessage(a: std.mem.Allocator, err: anyerror, facts: p.TransportDiagnostic) []const u8 {
    const name = @errorName(err);
    if (facts.attempts == 0) return name;
    const code = switch (err) {
        error.CurlTransport, error.PreSendConnect, error.PreSendTimeout => facts.curl_code,
        // The overall budget also covers setup, backoff and final publication.
        // A previous connect error or callback abort did not cause the deadline.
        error.RequestTimeout => null,
        error.Timeout => if (facts.curl_code == 28) facts.curl_code else null,
        else => return name,
    };
    const milestone: []const u8 = if (facts.response_body_seen) "response body started" else if (facts.response_head_seen) "response headers received" else if (facts.request_admitted) "request admitted, no response headers completed" else "no request admission recorded";
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeAll(name) catch return name;
    if (code) |n| if (n != 0) {
        w.print(": libcurl {d}: {s}", .{ n, libcurl.codeDescription(n) }) catch return name;
    };
    w.print("; {s}", .{milestone}) catch return name;
    if (facts.http_status) |status| w.print(" (HTTP {d})", .{status}) catch return name;
    return a.dupe(u8, w.buffered()) catch name;
}

/// 构造失败结果。message 是给用户排查用的原始失败原因（提供方原文或本地错误名），
/// 由调用方保证已做显示清洗与长度限制；这里不做分类翻译。
fn failure(kind: p.FailureKind, message: []const u8, status: ?u16, observed: bool) p.Outcome {
    return .{ .failure = .{ .kind = kind, .message = message, .http_status = status, .observed_content = observed } };
}

fn requestSecrets(authorization: []const u8, credential: ?*const codex_auth.RequestCredential) [3][]const u8 {
    if (credential) |auth| return .{ auth.access_token, auth.account_id, auth.redaction_refresh_token orelse "" };
    // The Chat/Responses bearer and Anthropic x-api-key share this owned key.
    return .{ authorization["Bearer ".len..], "", "" };
}

/// Classify a detached HTTP response with no request credentials.
pub fn classifyHttpError(allocator: std.mem.Allocator, status: u16, bytes: []const u8) p.Outcome {
    return classifyHttpErrorWith(allocator, status, bytes, .{});
}

fn classifyHttpErrorWith(allocator: std.mem.Allocator, status: u16, bytes: []const u8, policy: common.ErrorText) p.Outcome {
    return classifyProviderError(allocator, status, bytes, policy, null);
}

// OpenRouter can wrap a provider's denial in an opaque error.metadata.raw.
// Never surface that field (it can contain request data). Recognize only
// explicit regional unavailability, without granting retry or fallback.
fn regionalDenial(detail: j.Value) bool {
    const meta = j.get(detail, "metadata") orelse .null;
    for ([_]?[]const u8{ j.string(j.get(detail, "message")), j.string(j.get(meta, "raw")) }) |candidate| {
        const reason = candidate orelse continue;
        if (std.mem.find(u8, reason, "not available in your region") != null or
            std.mem.find(u8, reason, "not available in this region") != null or
            std.mem.find(u8, reason, "not available in your country") != null) return true;
    }
    return false;
}

fn classifyProviderError(allocator: std.mem.Allocator, status: u16, bytes: []const u8, policy: common.ErrorText, provider: ?cfg.providers.Id) p.Outcome {
    const parsed: ?j.Value = common.parse(allocator, bytes) catch null;
    const value: j.Value = parsed orelse .null;
    const detail = j.get(value, "error") orelse .null;
    const code = common.providerErrorCode(detail);
    var outcome = failure(classifyFields(status, code, j.string(j.get(detail, "param"))), "", status, false);
    outcome.failure.provider_code = code;
    if (provider == .openrouter and (status == 403 or status == 502) and regionalDenial(detail)) {
        outcome.failure.kind = .model;
        outcome.failure.message = "OpenRouter: this model is unavailable in your region. Choose another model with /model.";
    } else {
        const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
        outcome.failure.message = if (trimmed.len == 0) "empty error response body" else if (parsed != null)
            policy.fromValue(allocator, value) orelse "empty error response body"
        else if (policy.secrets.len != 0 and (std.mem.indexOfScalar(u8, "{[\"", trimmed[0]) != null or std.mem.indexOfScalar(u8, bytes, '\\') != null))
            // Malformed/undecodable JSON could contain an escaped credential.
            common.ErrorText.withheld
        else
            policy.line(allocator, bytes) orelse "empty error response body";
    }
    // usage 可能位于顶层或 error 对象内；根据字段名判断是 Chat 还是 Responses 格式。
    if (j.get(value, "usage") orelse j.get(detail, "usage")) |usage| {
        if (usage == .object) {
            const is_responses = j.get(usage, "input_tokens") != null or j.get(usage, "output_tokens") != null or
                j.get(usage, "input_tokens_details") != null or j.get(usage, "output_tokens_details") != null;
            outcome.failure.usage = common.usage(usage, is_responses);
            outcome.failure.raw_usage_json = j.encode(allocator, usage) catch null;
        }
    }
    return guardFailureUsage(outcome, policy);
}

fn guardFailureUsage(outcome: p.Outcome, policy: common.ErrorText) p.Outcome {
    var result = outcome;
    if (result == .failure) if (result.failure.raw_usage_json) |raw| {
        if (!policy.safeJson(raw)) result.failure.raw_usage_json = null;
    };
    return result;
}

/// 依据 HTTP 状态码、error.code 与 error.param 判定失败类型。
fn classifyFields(status: u16, code: ?p.ProviderErrorCode, param: ?[]const u8) p.FailureKind {
    // param 缺失，或指向 endpoint/protocol，才视为端点协议相关的错误。
    const endpoint_param = param == null or std.mem.eql(u8, param.?, "endpoint") or std.mem.eql(u8, param.?, "protocol");

    // 只有服务端明确声明不支持该协议时，才返回 unsupported_protocol 以允许降级。
    if ((status == 400 or status == 404 or status == 405) and endpoint_param and
        (code == .unsupported_protocol or code == .unsupported_endpoint)) return .unsupported_protocol;

    // Never infer fallback from arbitrary error prose or a generic HTTP status.
    if (status == 401 or status == 403) return .authentication;
    if (status == 429) return .rate_limit;
    if (status >= 500) return .server;
    if (code == .context_length_exceeded) return .context_limit;
    if (code == .model_not_found) return .model;
    return .invalid_argument;
}

// 验证：只有端点明确给出不支持协议的证据时才允许自动降级；错误文本不得回显密钥。
