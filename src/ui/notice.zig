//! Notification surfaces, setup hints and ordered transcript backlog.
const std = @import("std");

/// Conversation-only notice severity. Red/yellow never reach the footer.
pub const NoticeLevel = enum { plain, success, warning, failure };
pub const SettingsNotice = @import("../presentation/settings_notice.zig");
const NoticeSurface = enum { hidden, hint, transcript };
// Most captions need only an ordinary severity or surface. Name a cause only
// when a consumer really distinguishes its lifetime or interaction owner.
pub const NoticeKind = enum {
    quiet,
    hint,
    plain,
    warning,
    failure,
    restored,
    resume_blocked,
    waiting,
    operation_pending,
    syncing,
    confirm_stop,
    pasted_draft,
    capability_pending,
    queue_conflict,
    login_usage,
    approval_hint,
    settings_title,
    settings_hint,
    secret_hint,
    secret_empty,
    callback_hint,
    codex_failure,

    pub fn surface(kind: NoticeKind) NoticeSurface {
        return switch (kind) {
            .quiet => .hidden,
            .plain, .warning, .failure, .restored, .resume_blocked, .codex_failure => .transcript,
            else => .hint,
        };
    }

    pub fn level(kind: NoticeKind) NoticeLevel {
        return switch (kind) {
            .plain, .restored => .plain,
            .failure, .codex_failure => .failure,
            .warning, .resume_blocked => .warning,
            else => unreachable, // Hints and hidden activity have no transcript tone.
        };
    }
};
pub const ForegroundNotice = struct {
    kind: NoticeKind = .quiet,
    text: []const u8 = "Ready",
    event: u64 = 0,
    delivery: enum { fresh, retry, published } = .fresh,
    rejected_setup: ?SetupHint = null,
    rejected_owner: ?SettingsNotice.Event = null,
};

pub const selected_login_hint = "Use /login to sign in to the selected provider.";

pub const SetupHint = enum {
    select,
    login,
    model,
    unconfigured,

    pub fn text(setup: SetupHint) []const u8 {
        return switch (setup) {
            .select => Copy.pick_model,
            .login => selected_login_hint,
            .model => "Model unavailable. Choose another with /model.",
            .unconfigured => "Start with /login, then /model",
        };
    }
};

/// Deferred notices own their text until the renderer successfully publishes
/// a prefix. A failed allocation leaves a gap that later events cannot overtake.
pub const Deferred = struct {
    queue: std.ArrayList(struct { kind: NoticeKind, text: []u8 }) = .empty,
    gap: bool = false,

    pub fn push(self: *Deferred, a: std.mem.Allocator, value: ForegroundNotice) !void {
        if (self.gap) return;
        try self.queue.ensureUnusedCapacity(a, 1);
        const bytes = try a.dupe(u8, value.text);
        self.queue.appendAssumeCapacity(.{ .kind = value.kind, .text = bytes });
    }

    pub fn retire(self: *Deferred, a: std.mem.Allocator, count: usize) void {
        for (self.queue.items[0..count]) |item| a.free(item.text);
        self.queue.replaceRangeAssumeCapacity(0, count, &.{});
    }

    pub fn clear(self: *Deferred, a: std.mem.Allocator) void {
        self.retire(a, self.queue.items.len);
        self.queue.deinit(a);
        self.* = .{};
    }
};

/// Short status text shared by input paths. Keep decisions on typed states.
pub const Copy = struct {
    pub const pick_model = "Use /model to select a model";
    pub const review_address = "Review the full address. Press Enter to save.";
    pub const widen_address = "Widen window to review the full address before saving.";
    pub const settings_sync = "Wait for sync, then retry /settings.";
    pub const draft_restored = "Queued message restored as a draft";
    pub const already_taken = "This message can no longer be withdrawn.";
    pub const clipped_approval = "Preview cut off. Deny only (Esc).";
    pub const current_task = "Current task";
    pub const next_turn = "Next turn";
    pub const thinking_short = "Thinking setting not applied";
    pub const thinking_compact = "Thinking not applied";
    pub const login_saved = "Key saved locally";
};
