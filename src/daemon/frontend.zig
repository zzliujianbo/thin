//! UI-owned facade. Its callbacks read local immutable views/queues only.
//! The Client itself belongs exclusively to Communication until deinit joins it.
const std = @import("std");
const Client = @import("client.zig").Client;
const communication = @import("communication.zig");
const Communication = communication.Communication;
const action = @import("../ui/remote_action.zig");
const corecodex = @import("../core/codex_login.zig");
const session = @import("../ui/session_client.zig");
const tui = @import("../ui/tui.zig");
const config = @import("../core/config.zig");
const settings = @import("../core/settings.zig");
const runtime = @import("../core/runtime.zig");
const activity = @import("../presentation/activity.zig");

pub const Frontend = struct {
    a: std.mem.Allocator,
    communication: *Communication,
    view: *Client.Projection,
    retired: ?*Client.Projection = null,
    generation: u64 = 1,
    revision: u64,
    activity_floor: u64 = 0,
    suggestion_revision: u64 = 0,
    // The Client outlives this frontend. The receiver changes only this
    // atomic on termination, including during a blocked control exchange.
    suggestion_fence: ?*const std.atomic.Value(u64) = null,
    presentation_changed: bool = false,
    pub fn start(client: *Client) !*Frontend {
        const self = try client.a.create(Frontend);
        errdefer client.a.destroy(self);
        const view = try client.exportProjection();
        errdefer view.deinit();
        const revision = client.publication_revision;
        const allocator = client.a;
        const worker = try Communication.start(client);
        self.* = .{ .a = allocator, .communication = worker, .view = view, .revision = revision, .suggestion_fence = &client.suggestion_fence };
        return self;
    }

    pub fn deinit(self: *Frontend) void {
        self.communication.deinit();
        self.view.deinit();
        if (self.retired) |retired| retired.deinit();
        self.a.destroy(self);
    }

    fn from(raw: *anyopaque) *Frontend {
        return @ptrCast(@alignCast(raw));
    }

    fn adopt(self: *Frontend, view: communication.View) void {
        if (view.generation < self.generation) {
            view.projection.deinit();
            return;
        }
        // A completion can overtake already queued display items, even at the
        // same event watermark. Only an ordered publication (or the verified
        // baseline of a replacement view) owns the suggestion.
        const same = view.generation == self.generation;
        const take_hint = !same or (view.ordered and view.watermark >= self.activity_floor and view.revision >= self.suggestion_revision);
        if (take_hint) {
            // The UI compares the actually visible suggestion in observeAdvisories.
            // A hidden result must not repaint a draft or end passive resize.
            const hint = view.projection.state.suggestion;
            self.view.suggestion_stamp = view.projection.suggestion_stamp;
            self.view.snapshot.suggestion = hint;
            self.view.state.suggestion = hint;
            self.suggestion_revision = view.revision;
        } else {
            view.projection.suggestion_stamp = self.view.suggestion_stamp;
            view.projection.snapshot.suggestion = self.view.snapshot.suggestion;
            view.projection.state.suggestion = self.view.state.suggestion;
        }
        if (view.generation == self.generation and view.revision < self.revision) {
            // Configuration can overtake the display queue. Its newer revision
            // must not erase the older ordered terminal/idle acknowledgement.
            if (view.ordered and view.watermark >= self.activity_floor) {
                self.view.snapshot.busy = view.projection.snapshot.busy;
                self.view.snapshot.mode = view.projection.snapshot.mode;
                self.view.snapshot.task_kind = view.projection.snapshot.task_kind;
                self.view.state.busy = view.projection.snapshot.busy;
            }
            view.projection.deinit();
            return;
        }
        if (view.generation != self.generation) self.activity_floor = 0;
        if (!view.ordered) self.activity_floor = @max(self.activity_floor, view.watermark);
        if (view.generation == self.generation and ((!view.ordered and self.view.snapshot.busy) or
            (view.ordered and view.watermark < self.activity_floor)))
        {
            // A control reply cannot settle the previous task ahead of its
            // ordered terminal event. New sessions do not inherit this latch.
            view.projection.snapshot.busy = true;
            view.projection.state.busy = true;
        }
        self.presentation_changed = self.presentation_changed or view.generation != self.generation or
            view.projection.configuration_revision != self.view.configuration_revision or
            !std.meta.eql(self.view.state.log_error, view.projection.state.log_error) or !std.meta.eql(self.view.state.checkpoint_error, view.projection.state.checkpoint_error) or !std.meta.eql(self.view.state.title_error, view.projection.state.title_error) or
            !std.meta.eql(self.view.state.metadata_refresh, view.projection.state.metadata_refresh) or
            codexViewChanged(self.view.state.codex_login, view.projection.state.codex_login) or
            !self.view.state.background.eql(view.projection.state.background) or
            !std.meta.eql(self.view.state.quota, view.projection.state.quota) or
            !std.meta.eql(self.view.state.usage_totals, view.projection.state.usage_totals);
        if (self.retired) |retired| retired.deinit();
        self.retired = self.view;
        self.view = view.projection;
        self.generation = view.generation;
        self.revision = view.revision;
    }

    fn startAction(raw: *anyopaque, epoch: u64, value: action.Action) !u64 {
        const self = from(raw);
        return self.communication.submit(self.generation, epoch, value);
    }

    fn pollCompletion(raw: *anyopaque) ?action.Completion {
        const self = from(raw);
        // Drain before inspecting BOTH work queues. A producer racing these
        // reads leaves a new notification for the terminal wait set.
        self.communication.ready.drain();
        var result = self.communication.popCompletion() orelse return null;
        if (result.view) |view| {
            result.completion.obsolete = view.generation < self.generation;
            self.adopt(view);
        } else result.completion.obsolete = result.completion.request.generation < self.generation;
        return result.completion;
    }

    fn liveView(self: *Frontend) *Client.Projection {
        const view = self.view;
        if (self.suggestion_fence) |fence| {
            if (view.state.suggestion.status != .idle and view.suggestion_stamp != fence.load(.acquire)) {
                view.state.suggestion = .{};
                view.snapshot.suggestion = .{};
            }
        }
        return view;
    }

    fn current(raw: *anyopaque) tui.Connection.State {
        return from(raw).liveView().state;
    }
    fn snapshot(raw: *anyopaque) *const session.Snapshot {
        return &from(raw).liveView().snapshot;
    }
    fn buffered(raw: *anyopaque) bool {
        return from(raw).communication.buffered();
    }

    /// Nonblocking display-ACK admission. Validation uses the projection this
    /// frontend actually displayed: a watermark from a superseded control epoch
    /// is refused here instead of being recorded against the new view.
    fn acknowledge(raw: *anyopaque, epoch: u64, sequence: u64) !void {
        return acknowledgeRange(raw, epoch, 0, sequence);
    }

    /// Selective display proof from the UI: one exact inclusive range (or the
    /// prefix when `first == 0`). Nonblocking admission only; the bound watch
    /// socket owns the actual write, so control stays independent.
    fn acknowledgeRange(raw: *anyopaque, epoch: u64, first: u64, last: u64) !void {
        const self = from(raw);
        if (last == 0) return;
        if (first != 0 and first > last) return error.InvalidInput;
        if (epoch == 0 or epoch != self.view.snapshot.control_epoch) return error.StaleControl;
        return self.communication.acknowledgeRange(self.generation, epoch, first, last);
    }
    fn poll(raw: *anyopaque, _: std.mem.Allocator) !?session.Item {
        const self = from(raw);
        // Bounded even if a producer keeps supplying stale/view-only messages.
        for (0..Communication.display_capacity) |_| {
            var display = (try self.communication.popDisplay()) orelse return null;
            switch (display.value) {
                .view => |view| self.adopt(view),
                .activity => |update| {
                    if (display.generation != self.generation or update.revision <= self.revision) {
                        display.deinit();
                        continue;
                    }
                    // Task rows are invalidated by their visible layout in observeAdvisories.
                    if (update.jobs) |jobs| {
                        self.presentation_changed = self.presentation_changed or !self.view.state.background.eql(jobs);
                        self.view.a.free(self.view.activity_jobs);
                        self.view.activity_jobs = jobs.preview;
                        self.view.snapshot.background = jobs;
                        self.view.state.background = jobs;
                    }
                    if (update.tasks) |tasks| {
                        self.view.a.free(self.view.activity_rows);
                        self.view.activity_rows = tasks.rows;
                        self.view.snapshot.tasks = tasks;
                        self.view.state.tasks = tasks;
                    }
                    self.revision = update.revision;
                },
                .event => |item| {
                    if (display.generation != self.generation) {
                        display.deinit();
                        continue;
                    }
                    return item;
                },
            }
        }
        return null;
    }

    pub fn connection(self: *Frontend) tui.Connection {
        return .{
            .context = self,
            .current_fn = current,
            .configure_fn = noConfigure,
            .configure_provider_fn = noConfigureProvider,
            .codex_login_fn = noCodexLogin,
            .select_model_fn = noConfigure,
            .set_effort_fn = noEffort,
            .cycle_effort_fn = noCycle,
            .preference_fn = noPreference,
            .image_fn = noChoice,
            .suggestion_model_fn = noChoice,
            .proxy_fn = noProxy,
            .proxy_address_fn = noConfigure,
            .refresh_models_fn = noRefresh,
            .poll_models_fn = metadataOwned,
            .session_client = .{ .context = self, .vtable = &table },
            .async_actions = .{ .context = self, .start_fn = startAction, .poll_fn = pollCompletion, .wake_fd = self.communication.ready.fd },
        };
    }

    // Fail closed if any UI path accidentally invokes an old synchronous
    // callback. Never queue a mutation and then pretend it failed/succeeded.
    fn noConfigure(_: *anyopaque, _: []const u8) anyerror!void {
        return error.AsyncRequired;
    }
    fn noCodexLogin(_: *anyopaque, _: corecodex.Action, _: u64) anyerror!void {
        return error.AsyncRequired;
    }
    fn noConfigureProvider(_: *anyopaque, _: config.providers.Id, _: []const u8) anyerror!void {
        return error.AsyncRequired;
    }
    fn noEffort(_: *anyopaque, _: activity.ReasoningEffort) anyerror!void {
        return error.AsyncRequired;
    }
    fn noCycle(_: *anyopaque) anyerror!activity.ReasoningEffort {
        return error.AsyncRequired;
    }
    fn noPreference(_: *anyopaque, _: settings.Key, _: ?u32) anyerror!void {
        return error.AsyncRequired;
    }
    fn noChoice(_: *anyopaque, _: tui.Connection.ModelChoice) anyerror!void {
        return error.AsyncRequired;
    }
    fn noProxy(_: *anyopaque, _: []const u8, _: bool) anyerror!void {
        return error.AsyncRequired;
    }
    fn noRefresh(_: *anyopaque) anyerror!void {
        return error.AsyncRequired;
    }
    fn metadataOwned(raw: *anyopaque, _: bool) bool {
        // Communication owns polling; this callback only consumes a UI-local
        // publication notification. An idle menu must redraw when its immutable
        // projection changes, even if no task/body event accompanies it.
        const self = from(raw);
        const changed = self.presentation_changed;
        self.presentation_changed = false;
        return changed;
    }
    fn noSubmit(_: *anyopaque, _: u64, _: session.TaskKind, _: []const u8) anyerror!void {
        return error.AsyncRequired;
    }
    fn noEpoch(_: *anyopaque, _: u64) anyerror!void {
        return error.AsyncRequired;
    }
    fn noRevision(_: *anyopaque, _: u64, _: u64) anyerror!void {
        return error.AsyncRequired;
    }
    fn noConfirm(_: *anyopaque, _: u64, _: bool) anyerror!void {
        return error.AsyncRequired;
    }
    fn noApprove(_: *anyopaque, _: u64, _: u64, _: runtime.Decision) anyerror!void {
        return error.AsyncRequired;
    }
    fn noEnqueue(_: *anyopaque, _: u64, _: session.QueueKind, _: []const u8) anyerror!void {
        return error.AsyncRequired;
    }
    fn noWithdraw(_: *anyopaque, _: std.mem.Allocator, _: u64, _: u64) anyerror!?[]u8 {
        return error.AsyncRequired;
    }
    fn noManage(_: *anyopaque, _: std.mem.Allocator, _: session.Manage) anyerror!session.Outcome {
        return error.AsyncRequired;
    }
    fn detach(_: *anyopaque) void {} // Owner joins/cleans up after TUI restoration.

    const table: session.VTable = .{
        .snapshot_fn = snapshot,
        .poll_fn = poll,
        .buffered_fn = buffered,
        .acknowledge_fn = acknowledge,
        .acknowledge_range_fn = acknowledgeRange,
        .submit_fn = noSubmit,
        .cancel_fn = noEpoch,
        .cancel_clear_fn = noRevision,
        .set_confirming_fn = noConfirm,
        .approve_fn = noApprove,
        .enqueue_fn = noEnqueue,
        .withdraw_fn = noWithdraw,
        .manage_fn = noManage,
        .detach_fn = detach,
    };
};

fn codexViewChanged(old: corecodex.View, new: corecodex.View) bool {
    return old.generation != new.generation or old.status != new.status or old.failure != new.failure or
        !std.mem.eql(u8, old.authorizationUrl(), new.authorizationUrl());
}
