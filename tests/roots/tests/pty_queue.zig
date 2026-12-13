//! Queued inputs, steering, withdrawal and cancellation.
const pty_driver = @import("pty_driver.zig");
const Driver = pty_driver.Driver;
const PromptParts = pty_driver.PromptParts;
const access = pty_driver.access;
const approvalCancelScreen = pty_driver.approvalCancelScreen;
const c = pty_driver.c;
const check = pty_driver.check;
const checkConfirmationRow = pty_driver.checkConfirmationRow;
const exactDraft = pty_driver.exactDraft;
const now = pty_driver.now;
const promptParts = pty_driver.promptParts;
const regular = pty_driver.regular;
const statusField = pty_driver.statusField;
const std = pty_driver.std;

// Queued product scenarios deliberately reuse the real fork/PTY/ACK helpers.
// Stage markers contain only fixed fixture names; captured terminal bytes stay
// in the owned project on failure, never in the parent console.
pub fn queuedFile(d: *Driver, a: std.mem.Allocator, project: []const u8, name: []const u8) !void {
    const path = try a.dupeSentinel(u8, try std.fmt.allocPrint(a, "{s}/{s}", .{ project, name }), 0);
    const until = now() + 15000;
    while (now() < until) {
        if (access(path, 0) == 0) return;
        try check(c._errno().* == @backingInt(c.E.NOENT));
        try d.drain(20);
        if (!d.owned) return error.EarlyExit;
    }
    return error.QueuedFileDeadline;
}

fn queuedGate(d: *Driver, a: std.mem.Allocator, project: []const u8, name: []const u8) !void {
    std.debug.print("QUEUED_GATE={s}\n", .{name});
    try queuedFile(d, a, project, try std.fmt.allocPrint(a, "release-{s}", .{name}));
}

// Replay only through the LAST complete cursor ACK, never an in-flight diff.
pub fn queuedScreen(d: *Driver, a: std.mem.Allocator, since: usize, needles: []const []const u8) !void {
    const view = try a.create(regular.Screen);
    defer a.destroy(view);
    const until = now() + 15000;
    while (now() < until) {
        try d.drain(20);
        const raw = d.output[0..d.used];
        if (std.mem.lastIndexOf(u8, raw, "\x1b[?25h")) |ack| {
            if (ack >= since) {
                view.* = .{ .columns = d.columns };
                try view.replay(raw[0 .. ack + "\x1b[?25h".len]);
                var found = true;
                for (needles) |needle| found = found and view.visible(needle);
                if (found) return;
            }
        }
        if (!d.owned) return error.EarlyExit;
    }
    return error.QueuedScreenDeadline;
}

pub fn queuedKey(d: *Driver, a: std.mem.Allocator, bytes: []const u8, needles: []const []const u8) !void {
    const start = d.used;
    try d.send(bytes);
    try queuedScreen(d, a, start, needles);
}

pub fn queuedIdle(d: *Driver, _: std.mem.Allocator, since: usize) !void {
    try d.waitIdleUntil(since, now() + 15000);
}

fn queuedPrompt(d: *const Driver, row: []const u8) ?PromptParts {
    const p = promptParts(row, d.project, d.columns) orelse return null;
    if (!std.mem.eql(u8, p.model, "fixture-model") or p.mode == .local) return null;
    return p;
}

pub fn queuedDraft(d: *Driver, _: std.mem.Allocator, text: []const u8) !void {
    return queuedDraftAt(d, text, text.len);
}

pub fn queuedDraftAt(d: *Driver, text: []const u8, cursor: usize) !void {
    const until = now() + 15000;
    while (now() < until) {
        try d.drain(20);
        if (try d.acknowledgedScreen(0)) |view| {
            if (queuedPrompt(d, &view.grid[view.row])) |p| {
                if (exactDraft(view, p.editor, text, cursor)) return;
            }
        }
        if (!d.owned) return error.EarlyExit;
    }
    return error.QueuedComposerDeadline;
}

/// Receipt, not activity: `waitBusy` below matches only the renderer's spinner,
/// which is also drawn while an async submit is still pending (draw's `working`
/// includes presentationWaiting) and before acceptance clears the submitted
/// text. This waits instead for a FRESH complete acknowledged frame (cursor
/// ACK, no later partial frame) whose composer row is the actual cursor row and
/// shows the configured model prefix, the busy braille marker and an exactly
/// EMPTY editor tail: the task is accepted and the submitted draft is gone.
pub fn waitAcceptedBusy(d: *Driver, start: usize) !void {
    const until = now() + 10000;
    while (now() < until) {
        try d.drain(20);
        if (try d.acknowledgedScreen(start)) |view| {
            const row = &view.grid[view.row];
            if (queuedPrompt(d, row)) |p| {
                if (p.mode == .busy and exactDraft(view, p.editor, "", 0)) return;
            }
        }
        if (!d.owned) return error.EarlyExit;
    }
    return error.AcceptedBusyDeadline;
}

// The cursor row is the current editor, not a historical echo. Require a
// complete fresh ACK and the running marker alongside the exact fixture text.
pub fn selectionBusyFrame(d: *Driver, start: usize, slot: []const u8, draft: []const u8, rejected: bool) !void {
    const until = now() + 10000;
    var seen_fresh_ack = false;
    var last_cursor_row: usize = 0;
    var exact_composer_match = false;
    var has_exact_draft = false;
    var has_expected_rejection_notice = false;
    var has_steering = false;
    var observed_effort_minimal = false;
    var busy_marker_present = false;
    errdefer std.debug.print("SELECTION_FRAME_DIAG seenFreshAck={} lastCursorRow={d} exactComposerMatch={} hasExactDraft={} hasExpectedRejectionNotice={} hasSteering={} observedEffortMinimal={} busyMarkerPresent={} expectedRejected={}\n", .{ seen_fresh_ack, last_cursor_row, exact_composer_match, has_exact_draft, has_expected_rejection_notice, has_steering, observed_effort_minimal, busy_marker_present, rejected });
    while (now() < until) {
        try d.drain(20);
        if (try d.acknowledgedScreen(start)) |view| {
            const row = &view.grid[view.row];
            seen_fresh_ack = true;
            last_cursor_row = view.row;
            const parts = promptParts(row, d.project, d.columns);
            has_exact_draft = if (parts) |p| exactDraft(view, p.editor, draft, draft.len) else false;
            busy_marker_present = if (parts) |p| p.mode == .busy else false;
            observed_effort_minimal = std.mem.eql(u8, statusField(view, "Thinking: ") orelse "", slot);
            exact_composer_match = if (parts) |p| std.mem.eql(u8, p.model, "fixture-model") and
                observed_effort_minimal and busy_marker_present and has_exact_draft else false;
            has_expected_rejection_notice = view.visible("Only ordinary conversation text can be queued");
            has_steering = view.visible("Current task ");
            if (exact_composer_match and
                (!rejected or has_expected_rejection_notice))
            {
                try check(!has_steering);
                return;
            }
        }
        if (!d.owned) return error.EarlyExit;
    }
    return error.SelectionBusyFrameDeadline;
}

pub fn queuedScenario(d: *Driver, init: std.process.Init, mode: []const u8, project: []const u8) !void {
    const a = init.arena.allocator();
    errdefer {
        const path = std.fmt.allocPrint(a, "{s}/queued-pty.log", .{project}) catch unreachable;
        std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = d.output[0..d.used] }) catch {};
    }
    const steer = std.mem.eql(u8, mode, "test-queued-steer");
    const withdraw = std.mem.eql(u8, mode, "test-queued-withdraw");
    const cancel = std.mem.eql(u8, mode, "test-queued-cancel");
    const natural = std.mem.eql(u8, mode, "test-queued-natural");
    try check(steer or withdraw or cancel or natural);
    try d.waitIdle(0);
    const start = d.used;
    try d.send("queued-start\r");
    if (withdraw) {
        try queuedScreen(d, a, start, &.{"queued-held"});
    } else {
        // A tool caption/argument preview is NOT execution evidence.
        try queuedFile(d, a, project, "started");
        if (natural) try queuedFile(d, a, project, "natural-awaiting");
        try d.waitBusy(start);
    }
    try queuedKey(d, a, "keep-steer\r", &.{ "Current task", "keep-steer" });
    try queuedDraft(d, a, "");
    // Empty editor with Steering pending: repeated Ctrl+D must leave the
    // queue intact and accept the following explicit FollowUp.
    try d.send("\x04\x04");
    try queuedKey(d, a, if (withdraw) "old-follow\x1b\r" else "keep-follow\x1b\r", &.{ "Next turn", if (withdraw) "old-follow" else "keep-follow" });
    try queuedDraft(d, a, "");
    if (withdraw) {
        try queuedKey(d, a, "\x1b", &.{"old-follow"});
        try queuedDraft(d, a, "old-follow");
        try queuedGate(d, a, project, "withdrawn-follow");
        // Retyping after Ctrl-U and Enter creates a NEW Steering message.
        try queuedKey(d, a, "\x15new-steer\r", &.{ "Current task", "new-steer" });
        try queuedDraft(d, a, "");
        try queuedKey(d, a, "\x1b", &.{"new-steer"});
        try queuedDraft(d, a, "new-steer");
        // And a second recall can freely switch back to FollowUp.
        try queuedKey(d, a, "\x15new-follow\x1b\r", &.{ "Next turn", "new-follow" });
        try queuedDraft(d, a, "");
    }
    if (steer or withdraw) {
        try queuedGate(d, a, project, "queued");
        try queuedScreen(d, a, start, &.{"queued-follow-answer"});
        try queuedIdle(d, a, start);
        try queuedGate(d, a, project, "done");
    } else {
        try queuedKey(d, a, "preserved-draft", &.{"preserved-draft"});
        // Opening drops the whole read tail: neither repetition nor Enter can
        // approve. The fresh replay must still show the safe default.
        try queuedKey(d, a, "\x03\x03\r", &.{"> Continue"});
        const confirmation = try a.create(regular.Screen);
        defer a.destroy(confirmation);
        try approvalCancelScreen(d, confirmation);
        try checkConfirmationRow(confirmation, "Task running", "> Continue", "Stop and clear");
        try check(confirmation.visible("Current task") and confirmation.visible("keep-steer"));
        try check(confirmation.visible("Next turn") and confirmation.visible("keep-follow"));
        try queuedGate(d, a, project, "modal-default");
        // Each probe must cause an observable safe-selection transition.
        // Consecutive writes are NOT application read boundaries: without
        // these semantic ACKs a stop_feed tail could discard the later Esc.
        try queuedKey(d, a, "\x04\x04\x1b[B", &.{"> Stop and clear"});
        try queuedKey(d, a, "\x03\x03\r", &.{"> Continue"});
        try queuedKey(d, a, "\x1b[B", &.{"> Stop and clear"});
        try queuedKey(d, a, "\x1b[200~\r\x03\x1b[201~", &.{"> Continue"});
        try queuedKey(d, a, "\x1b", &.{ "Current task", "keep-steer", "Next turn", "keep-follow", "preserved-draft" });
        try queuedDraft(d, a, "preserved-draft");
        try queuedGate(d, a, project, "modal-dismissed");
        try queuedKey(d, a, "\x03", &.{"> Continue"});
        if (natural) {
            const natural_start = d.used;
            // Node releases the already-in-flight final response after this ACK.
            try queuedGate(d, a, project, "natural-release");
            try queuedScreen(d, a, natural_start, &.{ "queued-natural-answer", "Task ended", "> Continue" });
            try approvalCancelScreen(d, confirmation);
            try checkConfirmationRow(confirmation, "Task ended", "> Continue", "Clear queue");
            try queuedGate(d, a, project, "natural-finished");
        }
        // Selection and Enter in one read must NOT approve. One write is not
        // one read: the leading Up/Down may be ACKed alone while the trailing
        // Enter stays queued, so an intermediate dangerous ACK can precede that
        // tail Enter's safe reset. Therefore explicitly reselect safe and then
        // danger as separate semantic ACKs, and only trust the independent
        // Enter after the latest complete dangerous-option ACK.
        try queuedKey(d, a, "\x1b[B\r", &.{if (natural) "> Clear queue" else "> Stop and clear queue"});
        try queuedGate(d, a, project, "selected-not-approved");
        try queuedKey(d, a, "\x1b[A", &.{"> Continue"});
        try queuedKey(d, a, "\x1b[B", &.{if (natural) "> Clear queue" else "> Stop and clear queue"});
        const stop_start = d.used;
        try d.send("\r");
        try queuedIdle(d, a, stop_start);
        try queuedDraft(d, a, "preserved-draft");
        const cleared_view = try a.create(regular.Screen);
        defer a.destroy(cleared_view);
        cleared_view.* = .{ .columns = d.columns };
        const cleared_raw = d.output[0..d.used];
        const cleared_ack = std.mem.lastIndexOf(u8, cleared_raw, "\x1b[?25h").?;
        try cleared_view.replay(cleared_raw[0 .. cleared_ack + "\x1b[?25h".len]);
        for ([_][]const u8{ "keep-steer", "keep-follow", "> Continue", "> Stop and clear" }) |text| try check(!cleared_view.visible(text));
        try queuedGate(d, a, project, "cleared");
        // A fresh explicit task proves stale confirmation cannot cancel a new
        // epoch. No queued message is allowed to sneak ahead of this probe.
        const probe_start = d.used;
        try d.send("\x15after-clear\r");
        try queuedScreen(d, a, probe_start, &.{"queued-probe-answer"});
        try queuedIdle(d, a, probe_start);
        try queuedGate(d, a, project, "done");
    }
    try d.send("\x04");
    try d.finish(0);
}
