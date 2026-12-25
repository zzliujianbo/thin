//! Join each independent metadata fetch before the owner publishes that source.
const std = @import("std");
const cfg = @import("../core/config.zig");
const metadata = @import("model_metadata.zig");
const codex_oauth = @import("codex_oauth.zig");
const codex_auth = @import("../core/codex_auth.zig");
const p = @import("../core/protocol.zig");
const refresh_event = @import("../core/metadata_refresh.zig");
const ProviderId = cfg.providers.Id;

pub const MetadataFetch = *const fn (std.mem.Allocator, metadata.Request, ProviderId, ?[]const u8) anyerror!metadata.Listing;
pub const DevFetch = *const fn (std.mem.Allocator, metadata.Request) anyerror!metadata.Listing;
/// Codex listing borrows an acquired OAuth credential instead of an API key.
pub const MetadataCodexFetch = *const fn (std.mem.Allocator, metadata.Request, *const codex_auth.RequestCredential) anyerror!metadata.Listing;
pub const official_metadata_timeout_ms = 8000;
pub const models_dev_timeout_ms = 30000;

/// Each fetch owns its transport inputs until completion or cancellation.
pub const MetadataJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    // Independent owned snapshots: a joined official slot may be restarted
    // against a new config while the public request is still in flight.
    official_proxy: ?cfg.OwnedURL = null,
    dev_proxy: ?cfg.OwnedURL = null,
    dev_cancel: p.Cancellation = .{},
    fetch: MetadataFetch,
    dev_fetch: DevFetch,
    keys: [ProviderId.all.len]?[]u8 = @splat(null),
    workspace: cfg.providers.BailianWorkspace = .{},
    // Codex owns no API key: only an exact configured alias is borrowed, and
    // its credential is acquired through this job's own Manager. Both are
    // released after the official future is joined, never from the worker.
    codex_manager: ?*codex_oauth.Manager = null,
    codex_alias: ?[]u8 = null,
    codex_cancel: p.Cancellation = .{},
    codex_fetch: MetadataCodexFetch = metadata.fetchCodexListing,
    /// Private offline seam; production always acquires through the Manager.
    codex_source: ?codex_auth.CredentialSource = null,
    requested: u8 = 0,
    generations: metadata.Generations = @splat(0),
    credential_revisions: [ProviderId.all.len]u64 = @splat(0),
    succeeded: u8 = 0,
    listing: metadata.Listing = .{},
    started_ms: i64,
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    // Separate worker storage: neither worker reads/writes the other's results.
    dev_future: ?std.Io.Future(void) = null,
    dev_done: std.atomic.Value(bool) = .init(false),
    dev_listing: metadata.Listing = .{},
    dev_started_ms: i64 = 0,
    official_published: bool = false,
    dev_published: bool = false,
    // Owner-only, first publication/display failure for this whole job. Worker
    // success and later stages (including a login restart) cannot erase it.
    publication_failure: ?refresh_event.Result = null,

    /// Called by the owner. Publication and model selection remain in Session.
    pub fn poll(job: *MetadataJob) void {
        official_pending: {
            if (job.future) |*future| {
                if (job.done.load(.acquire)) {
                    future.await(job.io);
                } else if (std.Io.Clock.awake.now(job.io).toMilliseconds() - job.started_ms >= official_metadata_timeout_ms) {
                    // Stop the borrowed credential acquisition/listing first;
                    // the join below owns both waits.
                    job.codex_cancel.cancel();
                    future.cancel(job.io);
                } else break :official_pending;
                job.future = null;
                job.wipeKeys(); // Also handles cancellation before the worker starts.
                // The worker is joined, so its Manager/alias can be released;
                // a queued login restart prepares a fresh source of its own.
                job.releaseCodex();
            }
        }
        dev_pending: {
            if (job.dev_future) |*future| {
                if (job.dev_done.load(.acquire)) {
                    future.await(job.io);
                } else if (std.Io.Clock.awake.now(job.io).toMilliseconds() - job.dev_started_ms >= models_dev_timeout_ms) {
                    job.dev_cancel.cancel();
                    future.cancel(job.io);
                } else break :dev_pending;
                job.dev_future = null;
            }
        }
    }

    pub fn phase(self: *const MetadataJob) refresh_event.Phase {
        if (self.dev_future != null) return .waiting_public;
        if (self.future != null) return .waiting_official;
        return .finished;
    }

    pub fn failPublication(self: *MetadataJob, event: *refresh_event.Event, result: refresh_event.Result) void {
        if (self.publication_failure == null) self.publication_failure = result;
        event.publish(self.phase(), self.publication_failure.?);
    }

    pub fn run(self: *MetadataJob) void {
        defer self.done.store(true, .release);
        defer self.wipeKeys();
        for (ProviderId.all) |id| {
            // Codex is authenticated discovery, not an API-key listing.
            if (id == .openai_codex) continue;
            const index: usize = @intCast(@backingInt(id));
            const bit = @as(u8, 1) << @intCast(index);
            if (self.requested & bit == 0 or (id != .openrouter and self.keys[index] == null)) continue;
            var req = self.officialRequest() orelse return;
            if (id == .bailian) req.workspace = self.workspace;
            var values = self.fetch(self.allocator, req, id, self.keys[index]) catch |err| {
                if (err == error.Canceled) return;
                continue;
            };
            defer values.deinit(self.allocator);
            if (id == .bailian) values.workspace = req.workspace;
            metadata.mergeOfficial(self.allocator, &self.listing, &values, id) catch continue;
            self.succeeded |= bit;
        }
        self.runCodex();
    }
    pub fn remainingCodexMs(started_ms: i64, now_ms: i64) ?u32 {
        const elapsed = @max(@as(i128, 0), @as(i128, now_ms) - @as(i128, started_ms));
        if (elapsed >= official_metadata_timeout_ms) return null;
        return @intCast(@as(i128, official_metadata_timeout_ms) - elapsed);
    }
    fn codexRemaining(self: *MetadataJob) ?u32 {
        if (self.codex_cancel.isRequested()) return null;
        return remainingCodexMs(self.started_ms, @intCast(std.Io.Clock.awake.now(self.io).toMilliseconds()));
    }
    fn officialRequest(self: *MetadataJob) ?metadata.Request {
        return .{ .io = self.io, .env = self.env, .explicit_url = self.official_proxy, .cancel = &self.codex_cancel, .timeout_ms = self.codexRemaining() orelse return null };
    }
    /// A failed acquisition — including a credential awaiting reauthentication —
    /// never becomes a listing request, so no send bypasses the stored login.
    fn runCodex(self: *MetadataJob) void {
        if (self.requested & metadata.bit(.openai_codex) == 0) return;
        const alias = self.codex_alias orelse return;
        const source = self.codex_source orelse blk: {
            const manager = self.codex_manager orelse return;
            break :blk manager.source();
        };
        const acquire_ms = self.codexRemaining() orelse return;
        var credential = source.acquire(self.allocator, alias, &self.codex_cancel, acquire_ms) catch return;
        defer credential.deinit(self.allocator);
        const req = self.officialRequest() orelse return;
        var values = self.codex_fetch(self.allocator, req, &credential) catch return;
        defer values.deinit(self.allocator);
        metadata.mergeOfficial(self.allocator, &self.listing, &values, .openai_codex) catch return;
        self.listing.codex_source = metadata.codexSource(alias, credential.access_token);
        self.succeeded |= metadata.bit(.openai_codex);
    }
    /// Owner-only teardown; the caller has already joined the official future.
    pub fn releaseCodex(self: *MetadataJob) void {
        self.codex_cancel.cancel();
        if (self.codex_manager) |manager| manager.deinit();
        self.codex_manager = null;
        self.codex_source = null;
        if (self.codex_alias) |alias| self.allocator.free(alias);
        self.codex_alias = null;
        self.codex_cancel = .{};
    }
    pub fn runDev(self: *MetadataJob) void {
        defer self.dev_done.store(true, .release);
        const dev = self.dev_fetch(self.allocator, .{ .io = self.io, .env = self.env, .explicit_url = self.dev_proxy, .cancel = &self.dev_cancel, .timeout_ms = models_dev_timeout_ms }) catch return;
        self.dev_listing = dev;
    }
    pub fn wipeKeys(self: *MetadataJob) void {
        for (&self.keys) |*key| if (key.*) |bytes| {
            std.crypto.secureZero(u8, bytes);
            self.allocator.free(bytes);
            key.* = null;
        };
    }
    pub fn destroy(self: *MetadataJob) void {
        self.codex_cancel.cancel();
        self.dev_cancel.cancel();
        if (self.future) |*future| future.cancel(self.io);
        if (self.dev_future) |*future| future.cancel(self.io);
        if (self.official_proxy) |url| self.allocator.free(url);
        if (self.dev_proxy) |url| self.allocator.free(url);
        self.wipeKeys();
        self.releaseCodex();
        self.listing.deinit(self.allocator);
        self.dev_listing.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};
