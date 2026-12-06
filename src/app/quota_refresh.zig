//! Optional one-shot account read. The owner supplies the active frozen API
//! key or the exact Codex alias; this worker never borrows a mutable App or
//! initiates a token exchange. Every byte of private input dies with the job.
const std = @import("std");
const cfg = @import("../core/config.zig");
const quota = @import("../core/quota.zig");
const cache = @import("quota_cache.zig");
const Store = @import("auth_store.zig").Store;
const Cancellation = @import("../core/protocol.zig").Cancellation;
const Id = cfg.providers.Id;
const fs = @import("../platform/filesystem.zig");
const provider = @import("provider_quota.zig");

pub const Fetch = *const fn (*Job, provider.Credential) anyerror!quota.View;
pub const supported = provider.supported;

pub fn nextReset(view: *const quota.View) ?i64 {
    var first: ?i64 = null;
    inline for (.{ "primary", "secondary", "monthly" }) |field| {
        if (@field(view, field)) |window| if (window.reset_unix) |reset| {
            first = @min(first orelse reset, reset);
        };
    }
    return first;
}

pub fn expire(view: *quota.View, unix: i64) bool {
    var changed = false;
    inline for (.{ "primary", "secondary", "monthly" }) |field| {
        if (@field(view, field)) |window| if (window.reset_unix) |reset| if (reset <= unix) {
            @field(view, field) = null;
            changed = true;
        };
    }
    if (changed) {
        view.available = null; // No evidence about availability in the next window.
        view.stale = true;
    }
    return changed;
}

pub const Job = struct {
    backing: std.mem.Allocator,
    wiping: cfg.WipingAllocator,
    arena: std.heap.ArenaAllocator,
    // Root path/fd and immutable launch env outlive cancel/join. Root is a
    // VALUE: Session.initWithOptions returns a movable Session.
    root: fs.Root,
    env: *const std.process.Environ.Map,
    id: Id,
    input: []const u8,
    explicit_url: ?[]const u8,
    timeout_ms: u32,
    fetch: Fetch,
    client: ?provider.Client = null,
    reported: bool = false,
    cancel: Cancellation = .{},
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    view: ?quota.View = null,
    identity: ?cache.Digest = null,
    // Only the owner reads/writes discard_view. Admission is arbitrated with
    // the worker so an attach cannot burn an account's claim without its GET.
    discard_view: bool = false,
    admission: std.atomic.Value(enum(u8) { pending, admitted, revoked }) = .init(.pending),
    retry_after_cooldown: bool = false,
    next_ms: u64 = 0,

    pub fn invalidateForAttach(self: *Job) void {
        if (self.discard_view) return;
        self.discard_view = true;
        if (self.admission.cmpxchgStrong(.pending, .revoked, .acq_rel, .acquire) == null) self.cancel.cancel();
        // An already admitted GET can finish only into its original account's
        // cache. A single queued worker resolves the alias again before display.
    }

    pub fn start(root: fs.Root, env: *const std.process.Environ.Map, id: Id, input: []const u8, proxy: ?cfg.ProxyConfig, timeout_ms: u32, fetch: Fetch) !*Job {
        const a = root.allocator;
        const j = try a.create(Job);
        errdefer a.destroy(j);
        j.* = .{ .backing = a, .wiping = .{ .backing = a }, .arena = undefined, .root = root, .env = env, .id = id, .input = undefined, .explicit_url = null, .timeout_ms = @min(timeout_ms, 5000), .fetch = fetch };
        j.arena = .init(j.wiping.allocator());
        errdefer j.arena.deinit();
        j.input = try j.arena.allocator().dupe(u8, input);
        if (proxy) |route| j.explicit_url = try route.url(j.arena.allocator());
        j.future = try std.Io.concurrent(root.io, run, .{j});
        return j;
    }

    fn now(self: *Job) u64 {
        return @intCast(@max(0, std.Io.Clock.real.now(self.root.io).toMilliseconds()));
    }

    pub fn fetchOfficial(self: *Job, credential: provider.Credential) !quota.View {
        self.client = try provider.Client.init(self.wiping.allocator(), self.root.io, self.env, self.id, self.id.baseUrl(), self.explicit_url);
        return self.client.?.fetch(credential, &self.cancel, self.timeout_ms);
    }

    fn releaseClient(self: *Job) error{CleanupFailed}!void {
        if (self.client) |*client| try client.deinit();
        self.client = null;
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        defer self.releaseClient() catch {};
        self.perform() catch {};
    }

    fn perform(self: *Job) !void {
        const a = self.arena.allocator();
        var token = self.input;
        var account_id: ?[]const u8 = null;
        var expires: ?i64 = null;
        if (self.id == .openai_codex) {
            // Primary Codex also resolves this exact alias in the latest auth
            // store. Do not use the frozen declaration's possibly rotated token,
            // fall back to another alias, or perform an OAuth refresh POST.
            var store: Store = .{ .root = self.root };
            var tx = try store.beginTransaction(&self.cancel, self.timeout_ms);
            defer tx.deinit();
            var latest = try tx.loadLatest();
            defer cfg.release(&latest);
            const reg = latest.value.registry orelse return error.MissingRegistry;
            const decl = reg.find(self.input) orelse return error.UnknownProvider;
            if (!cfg.isCodexProvider(decl.connection)) return error.UnsupportedProtocol;
            const oauth = decl.connection.codex_oauth orelse return error.ApiKeyNotFound;
            account_id = try @import("codex_device.zig").accountId(a, oauth.access_token);
            token = try a.dupe(u8, oauth.access_token);
            expires = if (oauth.refresh_pending) 0 else oauth.expires_at_ms;
        }
        // Match the quota wire's printable, non-whitespace bearer requirement
        // before consuming a shared attempt. The app's config permits a wider set.
        if (token.len == 0 or token.len > 16384) return error.InvalidCredential;
        for (token) |c| if (c < 0x21 or c >= 0x7f) return error.InvalidCredential;
        self.identity = cache.account(self.id, account_id orelse token);
        const observe_start = std.Io.Clock.awake.now(self.root.io);
        const claim = while (true) {
            switch (try self.prepare(expires, observe_start.untilNow(self.root.io, .awake).toMilliseconds() < 5500)) {
                .done => return,
                .wait => try std.Io.sleep(self.root.io, .fromMilliseconds(100), .awake),
                .fetch => |nonce| break nonce,
            }
        };
        // Neither quota nor auth is locked during the billing GET. A follower
        // can observe the admitted account; unrelated accounts can claim/publish.
        var codex = @import("../core/codex_auth.zig").RequestCredential{ .access_token = @constCast(token), .account_id = @constCast(account_id orelse "") };
        const fresh = self.fetch(self, if (account_id != null) .{ .codex = &codex } else .{ .api_key = token }) catch null;
        try self.publish(claim, fresh);
    }

    const Decision = union(enum) { done, wait, fetch: [16]u8 };

    fn prepare(self: *Job, expires: ?i64, may_wait: bool) !Decision {
        var lease = try cache.Lease.open(self.root, self.identity.?, &self.cancel);
        defer lease.close();
        const ms = self.now();
        // The primary may renew this credential immediately. Neither spend a
        // shared claim nor delay the next demand or expose a cached allowance.
        if (expires) |expiry| if (expiry <= @as(i64, @intCast(ms))) {
            self.next_ms = ms;
            self.view = null;
            return .done;
        };
        var record = cache.Record{ .attempt_ms = ms, .view = .{ .provider = self.id, .status = .unavailable } };
        const prior = lease.load(self.id) catch |err| switch (err) {
            error.InvalidQuotaCache, error.UnsupportedQuotaVersion => {
                // Unknown prior attempt: install one shared cooldown rather
                // than an immediate duplicate GET. An unknown version first
                // requires a byte-exact backup; no I/O failure permits reset.
                if (self.cancel.isRequested()) return error.Canceled;
                if (err == error.UnsupportedQuotaVersion) try lease.archiveUnsupported();
                record.retry_after_cooldown = true;
                try lease.save(record);
                self.view = record.view;
                self.next_ms = ms +| cache.interval_ms;
                self.retry_after_cooldown = true;
                return .done;
            },
            else => return err,
        };
        if (prior) |previous| {
            record = previous;
            self.view = previous.view;
            // A wall-clock rollback must neither admit a duplicate GET nor
            // suppress requests indefinitely. Reanchor the existing cooldown.
            if (ms < record.attempt_ms) {
                record.attempt_ms = ms;
                try lease.save(record);
            }
            if (ms - record.attempt_ms < cache.interval_ms) {
                self.next_ms = record.attempt_ms +| cache.interval_ms;
                self.retry_after_cooldown = record.retry_after_cooldown;
                return if (may_wait and record.claim != null and ms - record.attempt_ms < 5500) .wait else .done;
            }
        }
        if (self.cancel.isRequested() or self.admission.cmpxchgStrong(.pending, .admitted, .acq_rel, .acquire) != null) return error.Canceled;
        record.attempt_ms = ms;
        record.retry_after_cooldown = false;
        record.view.stale = record.view.status == .ready;
        self.view = record.view;
        self.next_ms = ms +| cache.interval_ms;
        var nonce: [16]u8 = undefined;
        try self.root.io.randomSecure(&nonce);
        record.claim = nonce;
        try lease.save(record); // fail closed: no GET without a durable claim
        return .{ .fetch = nonce };
    }

    fn publish(self: *Job, nonce: [16]u8, fresh: ?quota.View) !void {
        var lease = try cache.Lease.open(self.root, self.identity.?, &self.cancel);
        defer lease.close();
        var current = (try lease.current(self.id)) orelse {
            self.view = null;
            return;
        };
        self.view = current.view;
        self.next_ms = current.attempt_ms +| cache.interval_ms;
        self.retry_after_cooldown = current.retry_after_cooldown;
        if (current.claim == null or !std.mem.eql(u8, &current.claim.?, &nonce)) return;
        current.claim = null; // clear even on provider failure, retaining cooldown and stale data
        if (fresh) |view| if (view.status == .ready and cache.valid(view, self.id)) {
            current.view = view;
            current.view.updated_unix = @intCast(self.now() / 1000);
            current.view.stale = false;
        };
        if (self.cancel.isRequested()) return error.Canceled;
        try lease.save(current);
        self.view = current.view;
    }

    pub fn close(self: *Job) error{CleanupFailed}!void {
        self.cancel.cancel();
        if (self.future) |*future| future.await(self.root.io);
        self.future = null;
        try self.releaseClient();
        self.destroyJoined();
    }

    pub fn destroyJoined(self: *Job) void {
        std.debug.assert(self.future == null and self.client == null);
        self.arena.deinit();
        self.backing.destroy(self);
    }
};
