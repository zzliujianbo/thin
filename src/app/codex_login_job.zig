//! Own the OAuth worker, callback rendezvous, timeout and credential cleanup.
const std = @import("std");
const codex_login = @import("../core/codex_login.zig");
const codex_oauth = @import("codex_oauth.zig");
const p = @import("../core/protocol.zig");

pub const CodexLoginJob = struct {
    io: std.Io,
    manager: *codex_oauth.Manager,
    alias: []u8,
    cancel: p.Cancellation = .{},
    mutex: std.Io.Mutex = .init,
    view: codex_login.View,
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,

    // Private rendezvous: the manager lends its bounded, wipe-on-return
    // buffer while waiting. No callback needs to be queued in Session memory.
    wake: std.Io.Condition = .init,
    output: ?[]u8 = null,
    received: usize = 0,
    prompted: bool = false,
    deadline: std.Io.Clock.Timestamp = undefined,

    pub fn start(a: std.mem.Allocator, io: std.Io, home: []const u8, env: *const std.process.Environ.Map, name: []const u8, generation: u64) !*CodexLoginJob {
        const alias = try a.dupe(u8, name);
        errdefer a.free(alias);
        const manager = try codex_oauth.Manager.init(a, io, home, env);
        errdefer manager.deinit();
        const job = try a.create(CodexLoginJob);
        errdefer a.destroy(job);
        job.* = .{ .io = io, .manager = manager, .alias = alias, .view = .{ .generation = generation, .status = .pending } };
        job.future = try std.Io.concurrent(io, CodexLoginJob.run, .{job});
        return job;
    }

    fn clearUrl(self: *CodexLoginJob) void {
        @memset(&self.view.url, 0);
        self.view.url_len = 0;
    }

    pub fn browserCallback(raw: *anyopaque, url: []const u8, out: []u8, cancel: *const p.Cancellation, timeout_ms: u32) !usize {
        const self: *CodexLoginJob = @ptrCast(@alignCast(raw));
        if (!codex_login.validAuthorizationUrl(url)) return error.InvalidAuthorizationUrl;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (cancel.isRequested() or self.cancel.isRequested()) return error.Cancelled;
        if (self.prompted) return error.InvalidSequence;
        self.prompted = true;
        self.deadline = .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
        self.output = out[0..@min(out.len, codex_login.max_callback_bytes)];
        @memcpy(self.view.url[0..url.len], url);
        self.view.url_len = @intCast(url.len);
        defer {
            self.output = null;
            self.received = 0;
            self.clearUrl();
        }
        errdefer std.crypto.secureZero(u8, out[0..self.received]);
        while (self.received == 0) {
            if (cancel.isRequested() or self.cancel.isRequested()) return error.Cancelled;
            self.wake.waitTimeout(self.io, &self.mutex, .{ .deadline = self.deadline }) catch |err| switch (err) {
                error.Timeout => return error.OAuthTimeout,
                error.Canceled => return error.Cancelled,
            };
        }
        if (cancel.isRequested() or self.cancel.isRequested()) return error.Cancelled;
        return self.received;
    }

    pub fn submit(self: *CodexLoginJob, generation: u64, callback: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const out = self.output orelse return error.InvalidSequence;
        if (generation != self.view.generation or self.received != 0 or self.cancel.isRequested() or self.deadline.untilNow(self.io).raw.nanoseconds >= 0) return error.InvalidSequence;
        if (callback.len == 0) return error.InvalidInput;
        if (callback.len > out.len) return error.InputTooLarge;
        @memcpy(out[0..callback.len], callback);
        self.received = callback.len;
        self.clearUrl();
        self.wake.signal(self.io);
    }

    pub fn requestCancel(self: *CodexLoginJob, generation: u64) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (generation != self.view.generation or self.view.status != .pending or self.cancel.isRequested()) return error.InvalidSequence;
        self.cancel.cancel();
        self.clearUrl();
        self.wake.signal(self.io);
    }
    fn run(self: *CodexLoginJob) void {
        defer self.done.store(true, .release);
        const result = self.manager.login(self.alias, &self.cancel, .{ .context = self, .callback_fn = browserCallback });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.clearUrl();
        if (result) |_| {
            self.view.status = .succeeded;
        } else |err| {
            if (err == error.Cancelled or err == error.Canceled or self.cancel.isRequested()) {
                self.view.status = .canceled;
            } else {
                self.view.status = .failed;
                self.view.failure = switch (err) {
                    error.OAuthTimeout => .expired,
                    error.OAuthDenied => .denied,
                    error.InvalidAuthorizationUrl, error.InvalidOAuthCallback => .invalid_response,
                    error.OAuthLoginConflict, error.AuthStoreBusy => .busy,
                    error.OAuthCommitFailed => .storage,
                    else => .other,
                };
            }
        }
    }
    pub fn snapshot(self: *CodexLoginJob) codex_login.View {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.view;
    }
    pub fn destroy(self: *CodexLoginJob, a: std.mem.Allocator) void {
        std.debug.assert(self.future == null);
        self.manager.deinit();
        a.free(self.alias);
        a.destroy(self);
    }
};
