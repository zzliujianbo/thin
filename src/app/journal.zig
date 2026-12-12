//! 本地诊断日志；不参与模型历史、授权或终态决策。
//! 明文日志只替换当前已知 key，不是 vault，也不扫描其他秘密。
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const r = @import("../core/runtime.zig");
const p = @import("../core/protocol.zig");
const diagnostics = @import("../core/diagnostics.zig");
const WipingAllocator = @import("../core/config.zig").WipingAllocator;
const logs = @import("log_store.zig");
const selections = @import("selection.zig");

const omitted = "[omitted]";

const RawJson = struct {
    bytes: []const u8,
    pub fn jsonStringify(self: @This(), writer: anytype) !void {
        try writer.print("{s}", .{self.bytes});
    }
};

const SelectionEvent = struct {
    snapshot: selections.Snapshot,
    seq: u64,
    turn: u64,
    timestamp_ms: i64,
    elapsed_ms: i64,
};

const DiagnosticEvent = struct { record: diagnostics.Record, seq: u64, turn: u64, timestamp_ms: i64, elapsed_ms: i64, dropped_total: u64 };
const Item = union(enum) {
    record: []u8,
    selection: SelectionEvent,
    diagnostic: DiagnosticEvent,

    fn size(self: Item) usize {
        return switch (self) {
            .record => |bytes| bytes.len,
            .selection => @sizeOf(SelectionEvent),
            .diagnostic => 0,
        };
    }
};

pub const Journal = struct {
    allocator: std.mem.Allocator,
    root: *fs.Root,
    key: []u8,
    /// Retain previous/other configured keys for this session's redaction.
    known_keys: std.ArrayList([]u8) = .empty,
    key_revision: std.atomic.Value(u64) = .init(0),
    store: logs.Store,
    protocol: p.Protocol = .auto,
    /// Owned metadata; never borrows old configuration strings.
    /// Recorded in the diagnostic JSONL only. The session checkpoint owns the durable copy.
    selection: ?selections.Snapshot = null,
    failure_code: std.atomic.Value(u16) = .init(0),
    started: bool = false,
    /// An authenticated existing conversation may change selection before its
    /// first submission in this process. Loading alone still starts no writer.
    resumed: bool = false,
    seq: u64 = 0,
    turn: u64 = 0,
    message_index: u64 = 0,
    /// Model-side batch payloads belong in canonical history, never in the
    /// plaintext diagnostic journal. Remember only identities for this group.
    private_batch_ids: std.ArrayList([32]u8) = .empty,
    began_ms: i64 = 0,
    first: bool = false,

    producer_mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    key_mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    wake: std.Io.Event = .unset,
    queue: std.ArrayList(Item) = .empty,
    diagnostic_outstanding: usize = 0,
    diagnostic_dropped: std.atomic.Value(u64) = .init(0),
    diagnostic_span: std.atomic.Value(u64) = .init(0),
    diagnostic_ready: std.atomic.Value(bool) = .init(false),
    outstanding: usize = 0,
    /// Owned queued bytes for lifecycle assertions; no capacity cap.
    bytes: usize = 0,
    stopping: bool = false,
    done: bool = false,
    worker: ?std.Io.Future(void) = null,
    // Tests only: cancellable stall without filesystem I/O.
    test_stall: if (@import("builtin").is_test) std.atomic.Value(bool) else void = if (@import("builtin").is_test) .init(false) else {},
    /// Tests may shorten the bounded flush deadline; production keeps 1000ms.
    test_flush_timeout_ms: u32 = 1000,

    fn lock(self: *Journal) void {
        std.debug.assert(std.c.pthread_mutex_lock(&self.mutex) == .SUCCESS);
    }

    fn unlock(self: *Journal) void {
        std.debug.assert(std.c.pthread_mutex_unlock(&self.mutex) == .SUCCESS);
    }

    fn fail(self: *Journal, err: anyerror) void {
        self.diagnostic_ready.store(false, .release);
        _ = self.failure_code.cmpxchgStrong(0, @intFromError(err), .acq_rel, .acquire);
        self.lock();
        self.stopping = true;
        self.unlock();
        self.wake.set(self.root.io);
    }

    fn accepting(self: *Journal) bool {
        self.lock();
        defer self.unlock();
        return !self.stopping;
    }

    fn release(self: *Journal, data: Item) void {
        const n = data.size();
        if (data == .record) {
            std.crypto.secureZero(u8, data.record);
            self.allocator.free(data.record);
        }
        self.lock();
        self.bytes -= n;
        self.outstanding -= 1;
        if (data == .diagnostic) self.diagnostic_outstanding -= 1;
        self.unlock();
    }

    fn pop(self: *Journal) ?Item {
        self.lock();
        defer self.unlock();
        if (self.queue.items.len == 0) {
            // Only the single consumer resets, after its previous wait returned.
            // Reset under the queue lock so enqueue cannot lose its wakeup.
            self.wake.reset();
            return null;
        }
        return self.queue.orderedRemove(0);
    }

    fn enqueue(self: *Journal, data: []u8) !void {
        try self.enqueueItem(.{ .record = data });
    }

    fn enqueueItem(self: *Journal, data: Item) !void {
        self.lock();
        if (self.stopping) {
            self.unlock();
            return error.LogStopped;
        }
        const bytes = std.math.add(usize, self.bytes, data.size()) catch |err| {
            self.unlock();
            return err;
        };
        self.queue.append(self.allocator, data) catch |err| {
            self.unlock();
            return err;
        };
        self.outstanding += 1;
        self.bytes = bytes;
        if (data == .diagnostic) self.diagnostic_outstanding += 1;
        self.unlock();
        self.wake.set(self.root.io);
    }

    fn writeRecord(self: *Journal, data: []const u8) !void {
        try self.store.start();
        const prefix_len = "{\"session\":\"".len + 32 + "\",".len;
        const line = try self.allocator.alloc(u8, prefix_len + data.len - 1);
        defer {
            std.crypto.secureZero(u8, line);
            self.allocator.free(line);
        }
        _ = try std.fmt.bufPrint(line[0..prefix_len], "{{\"session\":\"{s}\",", .{self.store.session_id});
        @memcpy(line[prefix_len..], data[1..]);
        try self.store.append(line);
    }

    fn writeDiagnostic(self: *Journal, event: DiagnosticEvent, data: anytype) !void {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer {
            std.crypto.secureZero(u8, writer.written());
            writer.deinit();
        }
        std.json.Stringify.value(.{ .schema = 1, .seq = event.seq, .turn = event.turn, .timestamp_ms = event.timestamp_ms, .elapsed_ms = event.elapsed_ms, .event = "diagnostic", .data = data, .dropped_total = event.dropped_total }, .{}, &writer.writer) catch return error.OutOfMemory;
        try self.writeRecord(writer.written());
    }

    fn writeItem(self: *Journal, item: Item) !void {
        switch (item) {
            .record => |data| try self.writeRecord(data),
            .diagnostic => |event| {
                const v = event.record;
                if (v.transport_diagnostic) |transport| return self.writeDiagnostic(event, .{
                    .stage = v.stage,
                    .phase = v.phase,
                    .result = v.result,
                    .protocol = v.protocol,
                    .model_failure = v.model_failure,
                    .http_status = v.http_status,
                    .transport_diagnostic = transport,
                });
                try self.writeDiagnostic(event, .{
                    .stage = v.stage,
                    .phase = v.phase,
                    .span_id = v.span_id,
                    .elapsed_ms = v.elapsed_ms,
                    .result = v.result,
                    .error_name = v.error_name,
                    .protocol = v.protocol,
                    .route_hash = v.route_hash,
                    .timeout_ms = v.timeout_ms,
                    .http_status = v.http_status,
                    .model_failure = v.model_failure,
                });
            },
            .selection => |event| {
                var writer: std.Io.Writer.Allocating = .init(self.allocator);
                defer {
                    std.crypto.secureZero(u8, writer.written());
                    writer.deinit();
                }
                std.json.Stringify.value(.{ .schema = 1, .seq = event.seq, .turn = event.turn, .timestamp_ms = event.timestamp_ms, .elapsed_ms = event.elapsed_ms, .event = "selection", .data = event.snapshot.view() }, .{}, &writer.writer) catch return error.OutOfMemory;
                try self.writeRecord(writer.written());
            },
        }
    }

    fn runWriter(self: *Journal) void {
        defer {
            self.store.deinit();
            while (self.pop()) |data| self.release(data);
            self.lock();
            self.done = true;
            self.unlock();
        }
        while (true) {
            if (@import("builtin").is_test) {
                if (self.test_stall.load(.acquire)) {
                    std.Io.sleep(self.root.io, .fromMilliseconds(5), .awake) catch |err| {
                        self.fail(err);
                        return;
                    };
                    continue;
                }
            }
            if (self.pop()) |data| {
                defer self.release(data);
                self.writeItem(data) catch |err| {
                    self.fail(err);
                    return;
                };
            } else {
                if (!self.accepting()) return;
                self.wake.wait(self.root.io) catch |err| {
                    self.fail(err);
                    return;
                };
            }
        }
    }

    /// One lifecycle owner, producer quiescent. Stable address and a thread-safe
    /// allocator required. Waits for queued/inflight records, not fsync.
    /// A healthy writer remains alive for subsequent records.
    pub fn flush(self: *Journal) void {
        self.wait(false);
    }

    /// Idempotent stop/drain/join. Cancellation is cooperative: uninterruptible
    /// kernel I/O cannot have an absolute wall-clock bound. Never detaches.
    pub fn finish(self: *Journal) void {
        self.diagnostic_ready.store(false, .release);
        self.lock();
        self.stopping = true;
        self.unlock();
        self.wake.set(self.root.io);
        self.wait(true);
    }

    fn wait(self: *Journal, finishing: bool) void {
        if (self.worker == null) return;
        const deadline = std.Io.Clock.awake.now(self.root.io).toMilliseconds() + self.test_flush_timeout_ms;
        while (true) {
            self.lock();
            const done = self.done;
            const drained = self.outstanding == 0;
            const stopping = self.stopping;
            self.unlock();
            if (done) {
                self.worker.?.await(self.root.io);
                self.worker = null;
                return;
            }
            if (!finishing and !stopping and drained) return;
            if (std.Io.Clock.awake.now(self.root.io).toMilliseconds() >= deadline) break;
            std.Io.sleep(self.root.io, .fromMilliseconds(2), .awake) catch break;
        }
        self.fail(error.LogFlushTimeout);
        self.worker.?.cancel(self.root.io);
        self.worker = null;
    }

    /// 不进行 I/O；key 独立持有，root 的生命周期必须覆盖 Journal。
    pub fn init(a: std.mem.Allocator, root: *fs.Root, key: []const u8) !Journal {
        return .{ .allocator = a, .root = root, .key = try a.dupe(u8, key), .store = logs.Store.init(a, root) };
    }

    /// Thread-safe registration; never forget an earlier credential.
    pub fn rememberKey(self: *Journal, key: []const u8) !void {
        if (!@import("../core/config.zig").validApiKey(key)) return error.InvalidApiKey;
        std.debug.assert(std.c.pthread_mutex_lock(&self.key_mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.key_mutex) == .SUCCESS);
        if (self.isKeyUnlocked(key)) return;
        const owned = try self.allocator.dupe(u8, key);
        errdefer {
            std.crypto.secureZero(u8, owned);
            self.allocator.free(owned);
        }
        try self.known_keys.append(self.allocator, owned);
        _ = self.key_revision.fetchAdd(1, .release);
    }

    /// Read-only while Runtime owns an accepted task. Reject entire memory
    /// evidence rather than persisting a partly redacted credential-bearing log.
    pub fn containsSecret(self: *const Journal, value: []const u8) bool {
        return self.nextSecret(value) != null;
    }

    /// Freeze the redaction set for an independent worker. Destination must be
    /// a caller-owned wiping arena (including on partial allocation failure).
    pub fn snapshotKeys(self: *Journal, arena: std.mem.Allocator) ![][]const u8 {
        std.debug.assert(std.c.pthread_mutex_lock(&self.key_mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.key_mutex) == .SUCCESS);
        var result: std.ArrayList([]const u8) = .empty;
        if (self.key.len != 0) try result.append(arena, try arena.dupe(u8, self.key));
        for (self.known_keys.items) |key| try result.append(arena, try arena.dupe(u8, key));
        return result.toOwnedSlice(arena);
    }

    fn isKey(self: *const Journal, value: []const u8) bool {
        const mutex = &@constCast(self).key_mutex;
        std.debug.assert(std.c.pthread_mutex_lock(mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(mutex) == .SUCCESS);
        return self.isKeyUnlocked(value);
    }

    fn isKeyUnlocked(self: *const Journal, value: []const u8) bool {
        if (self.key.len != 0 and std.mem.eql(u8, self.key, value)) return true;
        for (self.known_keys.items) |key| if (std.mem.eql(u8, key, value)) return true;
        return false;
    }
    /// Delay a suffix that may still become a credential on the next
    /// model chunk. The caller checks complete matches before this step.
    pub fn streamPrefix(self: *const Journal, value: []const u8) usize {
        const mutex = &@constCast(self).key_mutex;
        std.debug.assert(std.c.pthread_mutex_lock(mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(mutex) == .SUCCESS);
        var end = value.len;
        for (0..self.known_keys.items.len + 1) |index| {
            const key = if (index == 0) self.key else self.known_keys.items[index - 1];
            if (key.len == 0) continue;
            var at = value.len -| key.len;
            while (at < end) : (at += 1) {
                if (value[at] == key[0] and std.mem.startsWith(u8, key, value[at..])) {
                    end = at;
                    break;
                }
            }
        }
        return end;
    }

    const SecretMatch = struct { at: usize, len: usize };
    fn nextSecret(self: *const Journal, value: []const u8) ?SecretMatch {
        const mutex = &@constCast(self).key_mutex;
        std.debug.assert(std.c.pthread_mutex_lock(mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(mutex) == .SUCCESS);
        var found: ?SecretMatch = null;
        for (0..self.known_keys.items.len + 1) |index| {
            const key = if (index == 0) self.key else self.known_keys.items[index - 1];
            if (key.len == 0) continue;
            if (std.mem.find(u8, value, key)) |at| {
                if (found == null or at < found.?.at or (at == found.?.at and key.len > found.?.len)) found = .{ .at = at, .len = key.len };
            }
        }
        return found;
    }

    pub fn deinit(self: *Journal) void {
        self.finish();
        if (!self.done) self.store.deinit(); // No writer ever owned the store.
        std.debug.assert(self.outstanding == 0 and self.bytes == 0);
        std.debug.assert(std.c.pthread_mutex_destroy(&self.producer_mutex) == .SUCCESS);
        std.debug.assert(std.c.pthread_mutex_destroy(&self.mutex) == .SUCCESS);
        std.debug.assert(std.c.pthread_mutex_destroy(&self.key_mutex) == .SUCCESS);
        std.crypto.secureZero(u8, self.key);
        self.allocator.free(self.key);
        self.key = &.{};
        for (self.known_keys.items) |key| {
            std.crypto.secureZero(u8, key);
            self.allocator.free(key);
        }
        self.known_keys.deinit(self.allocator);
        self.private_batch_ids.deinit(self.allocator);
        self.queue.deinit(self.allocator);
    }

    /// Lifecycle owner only, before any producer/writer starts. No storage I/O.
    pub fn pinSessionID(self: *Journal, id: [32]u8) !void {
        if (self.started or self.worker != null or self.seq != 0) return error.SessionIDAlreadyStarted;
        try self.store.pinSessionID(id);
    }

    /// Owner-only, producer joined. No disk I/O or capacity wait after connection
    /// publication. Lazy writer creation can fail but never rolls back a live selection.
    pub fn setSelection(self: *Journal, candidate: anyerror!selections.Snapshot) void {
        const snapshot = candidate catch |err| {
            self.fail(err);
            return;
        };
        if (self.nextSecret(snapshot.model()) != null) {
            self.fail(error.SensitiveSelection);
            return;
        }
        self.selection = snapshot;
        if ((!self.started and !self.resumed) or self.failure() != null) return;
        self.enqueueSelection() catch |err| self.fail(err);
    }

    fn enqueueSelection(self: *Journal) !void {
        std.debug.assert(std.c.pthread_mutex_lock(&self.producer_mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.producer_mutex) == .SUCCESS);
        const snapshot = self.selection orelse return;
        const next = try std.math.add(u64, self.seq, 1);
        if (self.worker == null) {
            if (!self.accepting()) return error.LogStopped;
            self.worker = try std.Io.concurrent(self.root.io, runWriter, .{self});
        }
        try self.enqueueItem(.{ .selection = .{
            .snapshot = snapshot,
            .seq = next,
            .turn = self.turn,
            .timestamp_ms = std.Io.Clock.real.now(self.root.io).toMilliseconds(),
            .elapsed_ms = @max(0, std.Io.Clock.awake.now(self.root.io).toMilliseconds() - self.began_ms),
        } });
        self.seq = next;
    }

    /// 唯一允许 UI 线程并发读取的状态。
    pub fn failure(self: *const Journal) ?anyerror {
        const code = self.failure_code.load(.acquire);
        return if (code == 0) null else @errorFromInt(code);
    }

    pub fn diagnosticSink(self: *Journal) diagnostics.Sink {
        return .{ .context = self, .emit_fn = diagnosticEmit, .next_fn = diagnosticNext };
    }

    fn diagnosticActive(self: *Journal) bool {
        return self.diagnostic_ready.load(.acquire) and self.failure() == null;
    }

    fn diagnosticNext(ctx: ?*anyopaque) u64 {
        const self: *Journal = @ptrCast(@alignCast(ctx.?));
        if (!self.diagnosticActive()) return 0;
        var current = self.diagnostic_span.load(.monotonic);
        while (current != std.math.maxInt(u64)) {
            if (self.diagnostic_span.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |actual| {
                current = actual;
            } else return current + 1;
        }
        return 0;
    }

    fn diagnosticEmit(ctx: ?*anyopaque, record_: diagnostics.Record) void {
        const self: *Journal = @ptrCast(@alignCast(ctx.?));
        if (!self.diagnosticActive()) return;
        // Diagnostics cannot silently disappear under contention, but must not
        // wait indefinitely behind a producer formatting a large record.
        const started = std.Io.Clock.awake.now(self.root.io);
        while (std.c.pthread_mutex_trylock(&self.producer_mutex) != .SUCCESS) {
            if (started.untilNow(self.root.io, .awake).toMilliseconds() >= self.test_flush_timeout_ms) {
                self.fail(error.LogProducerTimeout);
                return;
            }
            std.Io.sleep(self.root.io, .fromMilliseconds(2), .awake) catch |err| {
                self.fail(err);
                return;
            };
        }
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.producer_mutex) == .SUCCESS);
        const next = std.math.add(u64, self.seq, 1) catch |err| {
            self.fail(err);
            return;
        };
        self.enqueueItem(.{ .diagnostic = .{
            .record = record_,
            .seq = next,
            .turn = self.turn,
            .timestamp_ms = std.Io.Clock.real.now(self.root.io).toMilliseconds(),
            .elapsed_ms = @max(0, std.Io.Clock.awake.now(self.root.io).toMilliseconds() -| self.began_ms),
            .dropped_total = self.diagnostic_dropped.load(.monotonic),
        } }) catch |err| {
            self.fail(err);
            return;
        };
        self.seq = next;
    }

    pub fn observer(self: *Journal) r.Observer {
        return .{ .context = self, .notify_fn = notify };
    }

    fn notify(ctx: ?*anyopaque, observation: r.Observation) void {
        const self: *Journal = @ptrCast(@alignCast(ctx.?));
        if (self.failure() != null or !self.accepting()) return;
        var wiping = WipingAllocator{ .backing = self.allocator };
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        self.observe(arena.allocator(), observation) catch |err| {
            self.fail(err);
        };
    }

    fn record(self: *Journal, a: std.mem.Allocator, event: []const u8, data: anytype) !void {
        std.debug.assert(std.c.pthread_mutex_lock(&self.producer_mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.producer_mutex) == .SUCCESS);
        var writer: std.Io.Writer.Allocating = .init(a);
        defer writer.deinit();
        const timestamp = std.Io.Clock.real.now(self.root.io).toMilliseconds();
        const elapsed = @max(0, std.Io.Clock.awake.now(self.root.io).toMilliseconds() - self.began_ms);
        const next = try std.math.add(u64, self.seq, 1);
        const envelope = .{ .schema = 1, .seq = next, .turn = self.turn, .timestamp_ms = timestamp, .elapsed_ms = elapsed, .event = event, .data = data };
        std.json.Stringify.value(envelope, .{}, &writer.writer) catch return error.OutOfMemory;
        const owned = try self.allocator.dupe(u8, writer.written());
        errdefer {
            std.crypto.secureZero(u8, owned);
            self.allocator.free(owned);
        }
        if (self.worker == null) self.worker = try std.Io.concurrent(self.root.io, runWriter, .{self});
        try self.enqueue(owned);
        self.seq = next;
        if (self.started and self.failure() == null) self.diagnostic_ready.store(true, .release);
    }

    fn callDigest(id: []const u8) [32]u8 {
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(id, &sum, .{});
        return sum;
    }

    fn isPrivateBatch(self: *const Journal, id: []const u8) bool {
        if (self.private_batch_ids.items.len == 0) return false;
        const sum = callDigest(id);
        for (self.private_batch_ids.items) |known| if (std.mem.eql(u8, &known, &sum)) return true;
        return false;
    }

    fn observe(self: *Journal, a: std.mem.Allocator, observation: r.Observation) !void {
        if (observation == .submitted) {
            self.private_batch_ids.clearRetainingCapacity();
            std.debug.assert(std.c.pthread_mutex_lock(&self.producer_mutex) == .SUCCESS);
            self.turn = std.math.add(u64, self.turn, 1) catch |err| {
                std.debug.assert(std.c.pthread_mutex_unlock(&self.producer_mutex) == .SUCCESS);
                return err;
            };
            self.began_ms = std.Io.Clock.awake.now(self.root.io).toMilliseconds();
            std.debug.assert(std.c.pthread_mutex_unlock(&self.producer_mutex) == .SUCCESS);
            self.first = false;
            if (!self.started) {
                self.started = true;
                const selection_view: ?selections.Snapshot.View = if (self.selection) |*snapshot| snapshot.view() else null;
                try self.record(a, "session", .{ .protocol = self.protocol, .selection = selection_view, .format = "jsonl", .plaintext = true, .redaction = "known_key_only" });
                try self.enqueueSelection();
            }
            const t = try self.jsonText(a, observation.submitted);
            try self.record(a, "user", t);
            return;
        }
        if (!self.started) return;
        switch (observation) {
            .submitted => unreachable,
            .compaction_committed => |commit| try self.record(a, "compacted", commit),
            .decision => |d| try self.record(a, "decision", .{ .id = d.id, .value = d.value }),
            .tool_completed => |c| {
                const t: Text = if (self.isPrivateBatch(c.call_id)) .{ .text = omitted, .source_bytes = c.result.text.len, .truncated = true, .omitted = true } else try self.jsonText(a, c.result.text);
                try self.record(a, "tool_result", .{ .call_id = (try self.jsonText(a, c.call_id)).text, .text = t.text, .source_bytes = t.source_bytes, .is_error = c.result.is_error, .canceled = c.result.canceled, .truncated = c.result.truncated or t.truncated, .omitted = t.omitted, .cleanup_failed = c.result.cleanup_failed });
            },
            .event => |event| switch (event) {
                .text => |v| try self.firstResponse(a, "text", v.len),
                .reasoning => |v| try self.firstResponse(a, "reasoning", v.len),
                .tool_preview => |v| try self.firstResponse(a, "tool_preview", v.arguments.len),
                // Ephemeral display snapshots and owner-only background notices
                // are not canonical archive or diagnostic records.
                .tool_views, .tool_view, .batch_progress, .background_completed, .retry_progress => {},
                .state => |v| {
                    if (v == .calling_model or v == .compacting) self.first = false;
                    try self.record(a, "state", .{ .state = v });
                },
                .user_committed => |value| {
                    // Runtime re-publishes the accepted direct input under id 0
                    // before the first model call so the checkpoint stays
                    // resumable. The submitted notification already logged that
                    // user row; only nonzero steering ids add a second row.
                    if (value.id == r.direct_input_id) return;
                    // Steering belongs to the accepted task, not a new submitted
                    // turn. Use the same bounded known-key redaction as prompts.
                    const t = try self.jsonText(a, value.text);
                    try self.record(a, "user", .{ .text = t.text, .source_bytes = t.source_bytes, .truncated = t.truncated, .omitted = t.omitted, .delivery = "steering", .input_id = value.id });
                },
                .permission_cleared => |id| try self.record(a, "permission_cleared", .{ .id = id }),
                .assistant_committed => |blocks| {
                    self.private_batch_ids.clearRetainingCapacity();
                    self.message_index = try std.math.add(u64, self.message_index, 1);
                    for (blocks, 0..) |block, index| switch (block) {
                        .text => |v| {
                            const t = try self.jsonText(a, v);
                            try self.record(a, "assistant", .{ .text = t.text, .message_index = self.message_index, .block_index = index, .source_bytes = t.source_bytes, .truncated = t.truncated, .omitted = t.omitted });
                        },
                        .tool_call => |v| {
                            const private = try @import("../util/batch_display.zig").isBatchCall(a, v);
                            if (private) try self.private_batch_ids.append(self.allocator, callDigest(v.id));
                            const args: Json = if (private) .{ .value = .{ .string = omitted }, .dropped = true } else try self.jsonValue(a, v.arguments);
                            const encoded_args = try encodeJson(a, args.value);
                            try self.record(a, "tool_call", .{ .call_id = (try self.jsonText(a, v.id)).text, .name = (try self.jsonText(a, v.name)).text, .arguments = RawJson{ .bytes = encoded_args }, .source_bytes = v.arguments.len, .omitted = args.dropped, .truncated = args.dropped, .message_index = self.message_index, .block_index = index });
                        },
                        .reasoning, .tool_result => {},
                    };
                },
                // 展示描述是带前缀的非结构化副本（如 Memory + JSON 内容），不能
                // 重新落盘绕过参数的语义脱敏。正文已在 tool_call.arguments 中记录。
                // 原始描述仍完整送往 UI 审批，这里只保留长度与明确省略标记。
                .permission => |v| try self.record(a, "permission", .{ .id = v.id, .tool_name = (try self.jsonText(a, v.tool_name)).text, .description = Text{ .text = omitted, .source_bytes = v.description.len, .truncated = true, .omitted = true } }),
                .tool_started => |v| try self.record(a, "tool_started", .{ .host_id = v.id, .name = (try self.jsonText(a, v.name)).text }),
                .tool_result => |v| try self.record(a, "tool_status", .{ .host_id = v.id, .name = (try self.jsonText(a, v.name)).text, .is_error = v.result.is_error, .canceled = v.result.canceled, .truncated = v.result.truncated, .cleanup_failed = v.result.cleanup_failed }),
                // Display-only estimate: no duplicate archive accounting path.
                .context_snapshot => {},
                .usage => |v| try self.record(a, "usage", v),
                .fallback => |v| try self.record(a, "fallback", .{ .protocol = v }),
                .compacted => {}, // Already recorded at the history swap, not from display delivery.
                .compaction_failed => |v| try self.record(a, "compaction_failed", .{ .error_name = @errorName(v.err) }),
                .compaction_skipped => |v| try self.record(a, "compaction_skipped", .{ .reason = @tagName(v.reason) }),
                .finished => |v| try self.record(a, "finished", .{
                    .dropped_total = self.diagnostic_dropped.load(.monotonic),
                    .status = v.status,
                    .detail = if (v.detail) |err| @errorName(err) else null,
                    .model_failure = v.model_failure,
                    .http_status = v.http_status,
                    .usage = v.usage,
                }),
            },
        }
    }

    fn firstResponse(self: *Journal, a: std.mem.Allocator, kind: []const u8, len: usize) !void {
        if (len == 0 or self.first) return;
        self.first = true;
        try self.record(a, "first_response", .{ .kind = kind });
    }

    const Text = struct { text: []const u8, source_bytes: usize, truncated: bool, omitted: bool };

    fn text(self: *Journal, a: std.mem.Allocator, input: []const u8) !Text {
        const value = try self.safe(a, input);
        const dropped = std.mem.eql(u8, value, omitted) and !std.mem.eql(u8, input, omitted);
        return .{ .text = value, .source_bytes = input.len, .truncated = dropped, .omitted = dropped };
    }

    /// Redact every known key without clipping; invalid UTF-8 is an error.
    fn safe(self: *Journal, a: std.mem.Allocator, input: []const u8) ![]const u8 {
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        if (self.nextSecret(input) == null) return input;
        const replacement = "[redacted]";
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var rest = input;
        while (self.nextSecret(rest)) |match| {
            out.writer.writeAll(rest[0..match.at]) catch return error.OutOfMemory;
            out.writer.writeAll(replacement) catch return error.OutOfMemory;
            rest = rest[match.at + match.len ..];
        }
        out.writer.writeAll(rest) catch return error.OutOfMemory;
        return try a.dupe(u8, out.written());
    }

    const Json = struct { value: std.json.Value, dropped: bool = false, parsed: bool = false, changed: bool = false };

    const Pair = struct { key: std.json.Value, value: std.json.Value };
    const RedactWork = union(enum) {
        visit: *std.json.Value,
        finish_string: struct { target: *std.json.Value, nested: *std.json.Value, original: []const u8, plain: Text, before: usize },
        finish_object: struct { target: *std.json.Value, pairs: []Pair },
    };

    fn jsonValue(self: *Journal, a: std.mem.Allocator, input: []const u8) !Json {
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        const parsed = std.json.parseFromSlice(std.json.Value, a, input, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| {
            if (err == error.OutOfMemory or err == error.DuplicateField) return err;
            const t = try self.text(a, input);
            return .{ .value = .{ .string = t.text }, .dropped = t.omitted, .changed = !std.mem.eql(u8, t.text, input) };
        };
        const root = try a.create(std.json.Value);
        root.* = parsed.value;
        var work: std.ArrayList(RedactWork) = .empty;
        defer work.deinit(a);
        try work.append(a, .{ .visit = root });
        var changes: usize = 0;
        var dropped = false;
        while (work.pop()) |entry| switch (entry) {
            .visit => |target| switch (target.*) {
                .string => |s| {
                    const plain = try self.text(a, s);
                    const nested = std.json.parseFromSlice(std.json.Value, a, s, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| {
                        if (err == error.OutOfMemory or err == error.DuplicateField) return err;
                        if (!std.mem.eql(u8, plain.text, s)) changes += 1;
                        dropped = dropped or plain.omitted;
                        target.* = .{ .string = plain.text };
                        continue;
                    };
                    const child = try a.create(std.json.Value);
                    child.* = nested.value;
                    try work.append(a, .{ .finish_string = .{ .target = target, .nested = child, .original = s, .plain = plain, .before = changes } });
                    try work.append(a, .{ .visit = child });
                },
                .number_string => |s| if (self.nextSecret(s) != null) {
                    target.* = .{ .string = "[redacted]" };
                    changes += 1;
                },
                .array => |array| {
                    var i = array.items.len;
                    while (i != 0) {
                        i -= 1;
                        try work.append(a, .{ .visit = &array.items[i] });
                    }
                },
                .object => |object| {
                    const pairs = try a.alloc(Pair, object.count());
                    var iter = object.iterator();
                    var i: usize = 0;
                    while (iter.next()) |item| : (i += 1) pairs[i] = .{ .key = .{ .string = item.key_ptr.* }, .value = item.value_ptr.* };
                    try work.append(a, .{ .finish_object = .{ .target = target, .pairs = pairs } });
                    while (i != 0) {
                        i -= 1;
                        try work.append(a, .{ .visit = &pairs[i].value });
                        try work.append(a, .{ .visit = &pairs[i].key });
                    }
                },
                else => {},
            },
            .finish_string => |state| {
                const clean = if (changes != state.before) try encodeJson(a, state.nested.*) else state.plain.text;
                if (!std.mem.eql(u8, clean, state.original)) changes += 1;
                dropped = dropped or state.plain.omitted;
                state.target.* = .{ .string = clean };
            },
            .finish_object => |state| {
                var clean: std.json.ObjectMap = .{};
                for (state.pairs) |pair| {
                    const key = pair.key.string;
                    if (clean.contains(key)) return error.RedactedKeyCollision;
                    try clean.put(a, key, pair.value);
                }
                state.target.* = .{ .object = clean };
            },
        };
        return .{ .value = root.*, .dropped = dropped, .parsed = true, .changed = changes != 0 };
    }

    const EncodeWork = union(enum) { value: std.json.Value, raw: []const u8, string: []const u8 };
    fn encodeJson(a: std.mem.Allocator, value: std.json.Value) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        encodeJsonInto(a, value, &out) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
        return try a.dupe(u8, out.written());
    }

    fn encodeJsonInto(a: std.mem.Allocator, value: std.json.Value, out: *std.Io.Writer.Allocating) !void {
        var work: std.ArrayList(EncodeWork) = .empty;
        defer work.deinit(a);
        try work.append(a, .{ .value = value });
        while (work.pop()) |entry| switch (entry) {
            .raw => |bytes| try out.writer.writeAll(bytes),
            .string => |bytes| try std.json.Stringify.value(bytes, .{}, &out.writer),
            .value => |v| switch (v) {
                .array => |array| {
                    try out.writer.writeByte('[');
                    try work.append(a, .{ .raw = "]" });
                    var i = array.items.len;
                    while (i != 0) {
                        i -= 1;
                        try work.append(a, .{ .value = array.items[i] });
                        if (i != 0) try work.append(a, .{ .raw = "," });
                    }
                },
                .object => |object| {
                    try out.writer.writeByte('{');
                    try work.append(a, .{ .raw = "}" });
                    var i = object.count();
                    while (i != 0) {
                        i -= 1;
                        try work.append(a, .{ .value = object.values()[i] });
                        try work.append(a, .{ .raw = ":" });
                        try work.append(a, .{ .string = object.keys()[i] });
                        if (i != 0) try work.append(a, .{ .raw = "," });
                    }
                },
                .number_string => |s| try out.writer.writeAll(s),
                .string => |s| try std.json.Stringify.value(s, .{}, &out.writer),
                .null => try out.writer.writeAll("null"),
                .bool => |v2| try std.json.Stringify.value(v2, .{}, &out.writer),
                .integer => |v2| try std.json.Stringify.value(v2, .{}, &out.writer),
                .float => |v2| try std.json.Stringify.value(v2, .{}, &out.writer),
            },
        };
    }

    fn jsonText(self: *Journal, a: std.mem.Allocator, input: []const u8) !Text {
        if (self.isKey(input)) return self.text(a, input);
        const json = try self.jsonValue(a, input);
        if (!json.parsed) return .{ .text = json.value.string, .source_bytes = input.len, .truncated = json.dropped, .omitted = json.dropped };
        if (!json.changed) return .{ .text = input, .source_bytes = input.len, .truncated = json.dropped, .omitted = json.dropped };
        const encoded = try encodeJson(a, json.value);
        return .{ .text = encoded, .source_bytes = input.len, .truncated = json.dropped, .omitted = json.dropped };
    }
};
