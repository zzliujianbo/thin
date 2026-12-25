//! Exclusive control-client owner and bounded UI handoff. This task may wait
//! for a control reply; the separate subscription receiver keeps reading and
//! the TUI never waits for this task. No callbacks or borrowed arenas cross
//! threads. Queue admission and remote completion are distinct operations.
const std = @import("std");
const Client = @import("client.zig").Client;
const action = @import("../ui/remote_action.zig");
const session = @import("../ui/session_client.zig");
const Cancellation = @import("../core/protocol.zig").Cancellation;
const Wakeup = @import("../platform/wakeup.zig").Wakeup;
const AckRanges = @import("stream_receiver.zig").AckRanges;

/// Idle poll window. Requests, ACKs, display pops and stream readiness all
/// signal a wake fd, so a quiet owner can sleep longer without delaying work.
const idle_poll_ms: c_int = 100;

pub const View = struct {
    generation: u64,
    revision: u64,
    watermark: u64,
    projection: *Client.Projection,
    /// Only an ordered stream snapshot can settle a running display. A control
    /// reply may update configuration, but cannot jump over queued terminal.
    ordered: bool,
};
pub const Display = struct {
    generation: u64,
    value: union(enum) { event: session.Item, view: View, activity: struct { a: std.mem.Allocator, revision: u64, jobs: ?@import("../core/background_status.zig").View, tasks: ?@import("../core/subagent_status.zig").View } },

    pub fn bytes(self: Display) usize {
        return switch (self.value) {
            .activity => |u| @sizeOf(Display) + (if (u.jobs) |jobs| std.mem.sliceAsBytes(jobs.preview).len else 0) + if (u.tasks) |tasks| std.mem.sliceAsBytes(tasks.rows).len + std.mem.sliceAsBytes(tasks.archive).len else 0,
            .event => |item| item.storage.len + @sizeOf(Display),
            .view => |view| view.projection.arena.queryCapacity() + @sizeOf(Display),
        };
    }
    pub fn deinit(self: *Display) void {
        switch (self.value) {
            .activity => |u| {
                if (u.jobs) |jobs| u.a.free(jobs.preview);
                if (u.tasks) |tasks| tasks.deinit(u.a);
            },
            .event => |*item| item.deinit(),
            .view => |view| view.projection.deinit(),
        }
    }
};
pub const Completed = struct {
    completion: action.Completion,
    view: ?View,

    pub fn deinit(self: *Completed) void {
        self.completion.deinit();
        if (self.view) |view| view.projection.deinit();
    }
};

pub const Communication = struct {
    /// Maximum display items processed per frontend turn, not a storage bound.
    pub const display_capacity = 64;
    client: *Client,
    a: std.mem.Allocator,
    io: std.Io,
    stop: Cancellation = .{},
    wake: Wakeup,
    ready: Wakeup,
    body_wait: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    requests: std.ArrayList(*action.Owned) = .empty,
    completions: std.ArrayList(Completed) = .empty,
    outstanding: usize = 0,
    next_ticket: u64 = 0,
    displays: std.ArrayList(Display) = .empty,
    display_head: usize = 0,
    failure: ?anyerror = null,
    /// Bounded, nonblocking UI admission of already-displayed ranges. Adjacent
    /// ranges coalesce; a hole is never bridged and never reduced to a max.
    ack_epoch: u64 = 0,
    ack_ranges: AckRanges = .{},
    /// Includes the range currently crossing the unlocked handoff. Concurrent
    /// display acknowledgements may only merge into the remaining suffix.
    ack_frozen: usize = 0,

    // Only the communication task advances this; ACK admission reads under mutex.
    generation: u64 = 1,
    // The following fields belong exclusively to the communication task.
    identity: Identity,
    revision: u64,
    stream_revision: u64,
    pending_view: ?Display = null,
    pending_event: ?Display = null,
    // Owner-only. A committed switch retains its original ticket until a real
    // projection can accompany it; no more Client operations in the interim.
    pending_switch: ?action.Completion = null,
    command_inflight: bool = false,
    hold_configuration: bool = false,
    deferred_failure: ?struct { identity: Identity, err: anyerror } = null,

    const Identity = struct {
        session_id: ?[32]u8,
        epoch: u64,
        view_serial: u64,
        fn of(client: *Client) Identity {
            return .{ .session_id = client.session, .epoch = client.epoch, .view_serial = client.view_serial };
        }
    };

    /// Caller must not touch client until deinit joins this owner. It may use a
    /// previously exported immutable Projection for the first UI frame.
    pub fn start(client: *Client) !*Communication {
        const a = client.a;
        const self = try a.create(Communication);
        errdefer a.destroy(self);
        var wake = try Wakeup.init();
        errdefer wake.deinit();
        var ready = try Wakeup.init();
        errdefer ready.deinit();
        self.* = .{ .client = client, .a = a, .io = client.io, .wake = wake, .ready = ready, .identity = Identity.of(client), .revision = client.publication_revision, .stream_revision = client.stream_publication_revision };
        client.wait_cancel = &self.stop;
        client.wait_progress_context = self;
        client.wait_progress_fn = progress;
        errdefer {
            client.wait_cancel = null;
            client.wait_progress_context = null;
            client.wait_progress_fn = null;
        }
        self.future = try std.Io.concurrent(client.io, run, .{self});
        return self;
    }

    fn lock(self: *Communication) void {
        std.debug.assert(std.c.pthread_mutex_lock(&self.mutex) == .SUCCESS);
    }
    fn unlock(self: *Communication) void {
        std.debug.assert(std.c.pthread_mutex_unlock(&self.mutex) == .SUCCESS);
    }

    /// Normal commands cannot consume the two slots reserved for stop/approval
    /// barriers. Accepted requests retain capacity through completion removal.
    pub fn submit(self: *Communication, generation: u64, epoch: u64, value: action.Action) !u64 {
        self.lock();
        const rejected: ?anyerror = if (self.stop.isRequested()) error.Canceled else if (self.next_ticket == std.math.maxInt(u64)) error.TicketExhausted else null;
        if (rejected) |err| {
            self.unlock();
            return err;
        }
        self.completions.ensureTotalCapacity(self.a, self.outstanding + 1) catch |err| {
            self.unlock();
            return err;
        };
        self.next_ticket += 1;
        const ticket = self.next_ticket;
        self.outstanding += 1;
        self.unlock();
        errdefer {
            self.lock();
            self.outstanding -= 1;
            self.unlock();
        }
        const request = try action.Owned.create(self.a, ticket, generation, epoch, value);
        errdefer request.deinit();
        self.lock();
        if (self.stop.isRequested()) {
            self.unlock();
            return error.Canceled;
        }
        self.requests.append(self.a, request) catch |err| {
            self.unlock();
            return err;
        };
        self.unlock();
        self.wake.notify();
        return ticket;
    }

    pub fn popCompletion(self: *Communication) ?Completed {
        self.lock();
        defer self.unlock();
        if (self.completions.items.len == 0) return null;
        const result = self.completions.orderedRemove(0);
        self.outstanding -= 1;
        return result;
    }

    pub fn popDisplay(self: *Communication) !?Display {
        self.lock();
        if (self.display_head == self.displays.items.len) {
            const failure = self.failure;
            self.failure = null;
            self.unlock();
            if (failure) |err| return err;
            return null;
        }
        if (self.switchPrecedesDisplay()) {
            self.unlock();
            return null;
        }
        const result = self.displays.items[self.display_head];
        self.display_head += 1;
        const live = self.displays.items.len - self.display_head;
        if (live == 0) {
            self.displays.clearRetainingCapacity();
            self.display_head = 0;
        } else if (self.display_head >= live) {
            std.mem.copyForwards(Display, self.displays.items[0..live], self.displays.items[self.display_head..]);
            self.displays.items.len = live;
            self.display_head = 0;
        }
        self.unlock();
        return result;
    }

    pub fn buffered(self: *Communication) bool {
        self.lock();
        defer self.unlock();
        return self.display_head != self.displays.items.len and !self.switchPrecedesDisplay();
    }

    // Called under mutex with a nonempty display FIFO. A switch may finish
    // between the UI's completion poll and display poll, even at equal epochs.
    fn switchPrecedesDisplay(self: *Communication) bool {
        const generation = self.displays.items[self.display_head].generation;
        for (self.completions.items) |*done| {
            if (done.completion.value == .managed and done.completion.value.managed.switched and
                generation >= done.view.?.generation) return true;
        }
        return false;
    }

    /// Nonblocking selective ACK admission for the UI thread: no RPC, no socket
    /// write and no wait for an owner reply. A stale epoch belongs to a replaced
    /// view and is refused, not recorded. A full set refuses rather than drops,
    /// so the UI keeps its exact display proof for retry.
    pub fn acknowledgeRange(self: *Communication, generation: u64, epoch: u64, first: u64, last: u64) !void {
        if (last == 0) return;
        if (first != 0 and first > last) return error.InvalidInput;
        self.lock();
        const rejected: ?anyerror = if (self.stop.isRequested()) error.Canceled else if (generation != self.generation or epoch == 0) error.StaleControl else null;
        if (rejected) |err| {
            self.unlock();
            return err;
        }
        if (self.ack_epoch != epoch) {
            // The previous epoch's ranges belong to the view that was replaced.
            self.ack_epoch = epoch;
            self.ack_ranges.clear();
            self.ack_frozen = 0;
        }
        self.ack_ranges.insert(self.a, first, last, self.ack_frozen) catch |err| {
            self.unlock();
            return err;
        };
        self.unlock();
        self.wake.notify();
    }

    const ack_batch_limit = 64;

    fn retireAcceptedLocked(self: *Communication) void {
        if (self.ack_frozen == 0) return;
        self.ack_ranges.items.replaceRangeAssumeCapacity(0, self.ack_frozen, &.{});
        self.ack_frozen = 0;
    }

    fn claimAck(self: *Communication) ?struct { epoch: u64, range: AckRanges.Range } {
        self.lock();
        // Yield to control requests even if receipts keep arriving during
        // handoff. Only discard the prefix already accepted by the receiver.
        if (self.ack_frozen == self.ack_ranges.count() or self.ack_frozen == ack_batch_limit) {
            self.retireAcceptedLocked();
            const more = self.ack_ranges.count() != 0;
            self.unlock();
            if (more) self.wake.notify();
            return null;
        }
        defer self.unlock();
        const range = self.ack_ranges.items.items[self.ack_frozen];
        // Freeze before releasing the lock. Otherwise an adjacent UI receipt
        // can extend this range after the copy and be skipped on success.
        self.ack_frozen += 1;
        return .{ .epoch = self.ack_epoch, .range = range };
    }

    fn failedAck(self: *Communication, epoch: u64, err: anyerror) void {
        self.lock();
        defer self.unlock();
        if (self.ack_epoch != epoch or self.ack_frozen == 0) return;
        switch (err) {
            error.StaleControl, error.InvalidInput => {
                self.ack_ranges.clear();
                self.ack_frozen = 0;
            },
            else => {
                // The receiver may be reconnecting. Retain the exact range,
                // including any new adjacent receipts, for a later attempt.
                self.ack_frozen -= 1;
                self.ack_ranges.releaseClaim(self.a, self.ack_frozen);
                self.retireAcceptedLocked();
            },
        }
    }

    fn forwardAck(self: *Communication) void {
        // A progress callback can run before a switch publishes its generation.
        if (!std.meta.eql(self.identity, Identity.of(self.client))) return;
        while (self.claimAck()) |claim| {
            self.client.admitAckRange(claim.epoch, claim.range.first, claim.range.last) catch |err| {
                self.failedAck(claim.epoch, err);
                return;
            };
        }
    }

    fn takeRequest(self: *Communication) ?*action.Owned {
        self.lock();
        const request = if (self.requests.items.len == 0) null else self.requests.orderedRemove(0);
        const more = self.requests.items.len != 0;
        self.unlock();
        // A single drained pulse may cover several submissions. Schedule
        // another round without skipping display work in the current one.
        if (more) self.wake.notify();
        return request;
    }

    fn synchronizeIdentity(self: *Communication) void {
        const identity = Identity.of(self.client);
        if (!std.meta.eql(identity, self.identity)) {
            self.identity = identity;
            self.lock();
            defer self.unlock();
            self.ack_ranges.clear();
            self.ack_frozen = 0;
            self.generation +%= 1;
            if (self.generation == 0) self.generation = 1;
        }
    }

    fn view(self: *Communication, ordered: bool) !View {
        const projection = try self.client.exportProjection();
        errdefer projection.deinit();
        return .{ .generation = self.generation, .revision = self.client.publication_revision, .watermark = if (ordered) self.client.cursor else self.client.cache_floor, .projection = projection, .ordered = ordered };
    }

    fn execute(self: *Communication, request: *action.Owned) void {
        self.executeUsing(request, Client.perform);
    }

    fn executeUsing(self: *Communication, request: *action.Owned, comptime perform: anytype) void {
        self.command_inflight = true;
        // These mutations are idle-only at the UI/owner boundary. Keep their
        // configuration private until the matching completion; the independent
        // receiver still owns and bounds incoming frames during the save.
        self.hold_configuration = switch (request.action) {
            .configure, .logout, .model, .effort, .cycle_effort, .preference, .image, .suggestion_model, .proxy, .proxy_address, .refresh_models => true,
            else => false,
        };
        defer {
            self.command_inflight = false;
            self.hold_configuration = false;
        }
        var completed: Completed = .{ .completion = .{ .request = request }, .view = null };
        const stale = self.pending_switch != null or request.generation != self.generation;
        if (stale) {
            completed.completion.failure = error.StaleControl;
        } else {
            completed.completion.value = perform(self.client, request.epoch, request.action) catch |err| failed: {
                completed.completion.failure = err;
                break :failed .none;
            };
        }
        // The UI needs the submit tag and generation, not the secret. Wipe
        // the private Owned copy even on stale control or failed exchange.
        if (request.action == .codex_login and request.action.codex_login.action == .submit) {
            std.crypto.secureZero(u8, @constCast(request.action.codex_login.action.submit));
            request.action.codex_login.action = .{ .submit = "" };
        }
        // Never attach B's projection to A's rejected ticket. If the switch
        // receipt was delivered first the frontend must recognize this as stale.
        if (stale) return self.deliver(completed);
        self.synchronizeIdentity();
        if (completed.completion.value == .managed and completed.completion.value.managed.switched) {
            self.pending_switch = completed.completion;
            _ = self.publishSwitch();
            return;
        }
        // Reading the next text fragment cannot change the session view.
        if (request.action == .quick and request.action.quick == .poll and request.generation == self.generation)
            return self.deliver(completed);
        completed.view = self.view(false) catch null;
        if (completed.view == null and completed.completion.failure == null) {
            // The operation may already be committed. This error must not cause
            // automatic resubmission, especially for submit/settings actions.
            completed.completion.failure = error.PublicationUnavailable;
        }
        self.deliver(completed);
    }

    fn publishSwitch(self: *Communication) bool {
        const completion = self.pending_switch orelse return true;
        const projection = self.view(false) catch return false;
        self.pending_switch = null;
        self.deliver(.{ .completion = completion, .view = projection });
        return true;
    }

    fn deliver(self: *Communication, completed: Completed) void {
        self.lock();
        self.completions.appendAssumeCapacity(completed);
        self.unlock();
        self.ready.notify();
    }

    fn publish(self: *Communication, item: Display) !void {
        if (try self.enqueueDisplay(item)) self.ready.notify();
    }

    // Only a single mergeable body run can wait for the next scheduled
    // draw. A change of event, epoch, generation or delivery range breaks
    // the run and must wake the consumer, as must all state publications.
    fn enqueueDisplay(self: *Communication, item: Display) !bool {
        self.lock();
        defer self.unlock();
        if (item.value == .event and self.display_head != self.displays.items.len) {
            const tail = &self.displays.items[self.displays.items.len - 1];
            if (tail.generation == item.generation and tail.value == .event) {
                // Bound only the coalescing batch, allowing geometric growth.
                // An oversized source or full batch stays a complete next item.
                if (try tail.value.event.appendText(&item.value.event, session.max_item_bytes)) {
                    var consumed = item;
                    consumed.deinit();
                    return self.display_head + 1 != self.displays.items.len or !self.body_wait.load(.acquire);
                }
            }
        }
        try self.displays.append(self.a, item);
        return self.display_head + 1 != self.displays.items.len or item.value != .event or
            !item.value.event.liveBody() or !self.body_wait.load(.acquire);
    }

    fn flushPending(self: *Communication) !bool {
        if (self.pending_view) |view_| {
            self.publish(view_) catch |err| return if (err == error.OutOfMemory) false else err;
            self.pending_view = null;
        }
        if (self.pending_event) |event| {
            self.publish(event) catch |err| return if (err == error.OutOfMemory) false else err;
            self.pending_event = null;
        }
        return true;
    }

    fn publication(self: *Communication) !Display {
        const client = self.client;
        // Deltas require the immediately preceding publication. Otherwise
        // export a full baseline, including rows from the ordered watch cache.
        if (self.revision +% 1 == client.publication_revision and client.activity_publication_revision == client.publication_revision) {
            const jobs = if (client.activity_jobs_changed) try client.state.background.clone(self.a) else null;
            errdefer if (jobs) |owned| self.a.free(owned.preview);
            return .{ .generation = self.generation, .value = .{ .activity = .{ .a = self.a, .revision = client.publication_revision, .jobs = jobs, .tasks = if (client.activity_tasks_changed) try client.state.tasks.clone(self.a) else null } } };
        }
        return .{ .generation = self.generation, .value = .{ .view = try self.view(self.stream_revision != client.stream_publication_revision) } };
    }

    fn produce(self: *Communication) !bool {
        // A new launcher/session must not become visible mid-command. Its
        // matching completion publishes the identity first; old-view stream
        // work may still progress while the identity remains unchanged.
        if (self.command_inflight and (self.hold_configuration or !std.meta.eql(Identity.of(self.client), self.identity))) return false;
        if (!try self.flushPending()) return false;
        const event = try self.client.nextDisplay();
        if (self.client.watch_rebuild_pending) return false;
        self.synchronizeIdentity();
        if (self.revision != self.client.publication_revision) {
            const display = self.publication() catch |err| {
                // nextDisplay removed the head and left its capacity intact.
                // Retain the exact event until its preceding view is queued.
                if (event) |item| self.client.restoreDisplay(item);
                return if (err == error.OutOfMemory) false else err;
            };
            self.pending_view = display;
            self.revision = self.client.publication_revision;
            self.stream_revision = self.client.stream_publication_revision;
        }
        if (event) |item| {
            self.pending_event = .{ .generation = self.generation, .value = .{ .event = item } };
            // On OOM the merged prefix remains owned here, and the first
            // unmerged item stays at the client cursor for the next turn.
            self.client.mergePendingText(&self.pending_event.?.value.event) catch |err|
                return if (err == error.OutOfMemory) false else err;
        }
        return self.flushPending();
    }

    /// Control waits still service already-received stream frames. No control
    /// recursion, UI callback, reconnect, or unbounded work is allowed here.
    fn progress(raw: ?*anyopaque) !void {
        const self: *Communication = @ptrCast(@alignCast(raw orelse return));
        if (self.deferred_failure != null) return;
        // The ACK rides its own bound watch socket, so a control reply that is
        // still outstanding cannot delay retiring already-displayed events.
        self.forwardAck();
        for (0..64) |_| {
            const room = self.produce() catch |err| {
                // A malformed consumed frame must not disappear merely because
                // it arrived during an unrelated control wait.
                self.deferred_failure = .{ .identity = Identity.of(self.client), .err = err };
                return;
            };
            if (!room) break;
            if (!self.client.displayBuffered()) break;
        }
    }

    fn run(self: *Communication) void {
        self.loop() catch |err| {
            self.stop.cancel();
            self.lock();
            self.failure = err;
            self.unlock();
            self.ready.notify();
        };
    }

    fn applyDeferredFailure(self: *Communication) void {
        const failure = self.deferred_failure orelse return;
        self.deferred_failure = null;
        // A /resume can finish while the old watch has an outstanding error.
        // Never detach its replacement, even if both workers granted epoch 1.
        if (!std.meta.eql(failure.identity, Identity.of(self.client))) return;
        self.client.dropDisplayView();
        self.synchronizeIdentity();
        self.lock();
        self.failure = failure.err;
        self.unlock();
        self.ready.notify();
    }

    fn loop(self: *Communication) !void {
        var metadata_at: i128 = 0;
        while (!self.stop.isRequested()) {
            self.wake.drain();
            if (!self.publishSwitch()) {
                // The frontend cannot yet address the new generation. Answer
                // queued controls as stale (including urgent cancels) without
                // touching either worker. Stop wakes the same bounded wait.
                if (self.takeRequest()) |request| self.execute(request) else try self.wait(false);
                continue;
            }
            self.applyDeferredFailure();
            self.forwardAck();
            // At most one control action per round; even a full display queue
            // cannot prevent its reserved cancellation/completion channel.
            if (self.takeRequest()) |request| self.execute(request);
            if (self.stop.isRequested()) break;
            if (self.pending_switch != null) continue;
            self.applyDeferredFailure();
            var room = true;
            for (0..64) |_| {
                room = self.produce() catch |err| failed: {
                    self.client.dropDisplayView();
                    self.synchronizeIdentity();
                    self.lock();
                    self.failure = err;
                    self.unlock();
                    self.ready.notify();
                    break :failed false;
                };
                if (!room or !self.client.displayBuffered()) break;
            }
            self.forwardAck();
            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now >= metadata_at and (self.client.conn != null or self.client.control != null)) {
                _ = self.client.perform(self.client.epoch, .{ .poll_metadata = false }) catch {};
                metadata_at = now + 250;
            }
            try self.wait(room);
        }
    }

    fn wait(self: *Communication, room: bool) !void {
        var descriptors = [_]std.c.pollfd{
            .{ .fd = self.wake.fd, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = if (room) (if (self.client.stream) |stream| stream.ready.fd else -1) else -1, .events = std.c.POLL.IN, .revents = 0 },
        };
        if (room and self.client.displayBuffered()) return;
        const result = std.c.poll(&descriptors, descriptors.len, idle_poll_ms);
        if (result < 0 and std.c._errno().* != @backingInt(std.c.E.INTR)) return error.Transport;
    }

    /// Return exclusive Client ownership to the caller only after join. Worker
    /// shutdown/receipt policy remains the caller's existing responsibility.
    pub fn deinit(self: *Communication) void {
        self.stop.cancel();
        self.wake.notify();
        if (self.future) |*future| future.await(self.io);
        self.client.wait_cancel = null;
        self.client.wait_progress_context = null;
        self.client.wait_progress_fn = null;
        for (self.requests.items) |owned| owned.deinit();
        self.requests.deinit(self.a);
        if (self.pending_switch) |*owned| owned.deinit();
        for (self.completions.items) |*owned| owned.deinit();
        self.completions.deinit(self.a);
        for (self.displays.items[self.display_head..]) |*owned| owned.deinit();
        self.displays.deinit(self.a);
        self.ack_ranges.deinit(self.a);
        if (self.pending_view) |*owned| owned.deinit();
        if (self.pending_event) |*owned| owned.deinit();
        self.wake.deinit();
        self.ready.deinit();
        std.debug.assert(std.c.pthread_mutex_destroy(&self.mutex) == .SUCCESS);
        self.a.destroy(self);
    }
};
