//! Approval, cancellation and local command scenarios.
const pty_driver = @import("pty_driver.zig");
const Driver = pty_driver.Driver;
const approvalCancelScreen = pty_driver.approvalCancelScreen;
const c = pty_driver.c;
const check = pty_driver.check;
const composerKind = pty_driver.composerKind;
const exactDraft = pty_driver.exactDraft;
const mkdir = pty_driver.mkdir;
const now = pty_driver.now;
const promptParts = pty_driver.promptParts;
const regular = pty_driver.regular;
const reset_bold = pty_driver.reset_bold;
const spinner_theme = pty_driver.spinner_theme;
const std = pty_driver.std;
const pty_queue = @import("pty_queue.zig");
const queuedIdle = pty_queue.queuedIdle;
const queuedScreen = pty_queue.queuedScreen;

// Approval choices own the composer row; both Y/N labels must fit there and
// never be committed to native scrollback.
fn checkApprovalRow(view: *const regular.Screen) !void {
    try Driver.checkComposerTail(view);
    const row = &view.grid[view.row];
    try check(std.mem.indexOf(u8, row, "Allow once") != null);
    try check(std.mem.indexOf(u8, row, "Deny") != null);
    try check(view.count("Allow once") == 1);
    for (view.history[0..view.history_len]) |line| {
        try check(std.mem.indexOf(u8, &line, "Allow once") == null);
    }
}

// Opening and every PageDown share the original one-shot 15s screen budget.
// Only a fresh, fully acknowledged frame may advance the three-line preview;
// PageDown moves its window by two rows without selecting or allowing a call.
fn approvalCancelPreview(d: *Driver, view: *regular.Screen, start: usize) !void {
    const until = now() + 15000;
    var since = start;
    var pages: usize = 0;
    std.debug.print("APPROVAL_CANCEL_CHECKPOINT=preview-await\n", .{});
    while (now() < until) {
        try d.drain(20);
        if (try d.acknowledgedScreen(since)) |current| {
            if (current.visible("Allow once")) {
                try checkApprovalRow(current);
                const ghost_visible = current.visible("GHOST-CANCEL-ONLY");
                std.debug.print("APPROVAL_CANCEL_PREVIEW page={d} ghost_visible={any}\n", .{ pages, ghost_visible });
                if (ghost_visible) {
                    view.* = current.*;
                    return;
                }
                if (pages == 8) return error.ApprovalCancelPreviewPageLimit;
                since = d.used;
                try d.send("\x1b[6~");
                pages += 1;
            }
        }
        if (!d.owned) return error.EarlyExit;
    }
    return error.ApprovalCancelPreviewDeadline;
}

fn checkApprovalCancelRestored(d: *const Driver, view: *const regular.Screen, draft: []const u8) !void {
    std.debug.print("APPROVAL_CANCEL_SCREEN last_visible={any} prior_total={d} history={d}\n", .{ view.visible("PRIOR-CANCEL-17"), view.count("PRIOR-CANCEL-"), view.history_len });
    try check(view.visible("PRIOR-CANCEL-17"));
    var marker: [32]u8 = undefined;
    var visible_prior: usize = 0;
    for (0..18) |i| {
        const text = try std.fmt.bufPrint(&marker, "PRIOR-CANCEL-{d:0>2}", .{i});
        // count includes history AND grid: restore must not reprint old rows.
        try check(view.count(text) == 1);
        if (view.visible(text)) visible_prior += 1;
    }
    try check(view.count("Allow once") == 0 and view.count("GHOST-CANCEL-ONLY") == 0);
    // The closed panel must not leave stale rows below the composer.
    try Driver.checkComposerTail(view);
    const composer = &view.grid[view.row];
    const p = promptParts(composer, d.project, d.columns) orelse return error.MissingPrompt;
    try check(std.mem.eql(u8, p.model, "fixture-model") and p.mode == .idle);
    try check(exactDraft(view, p.editor, draft, draft.len));
    // Catch the original screenful of erased body, not just a surviving tail
    // marker. This compact fixture leaves many prior lines in the viewport.
    // The denied call owns a failure-detail row and the task owns its total-time
    // row, so two fewer prior markers fit than before.
    try check(visible_prior >= 6);
    var occupied: usize = 0;
    var blanks: usize = 0;
    var longest_blank: usize = 0;
    // Only rows above the composer are checked for erased transcript content;
    // rows below it are already verified blank.
    for (view.grid[0..view.row]) |row| {
        if (std.mem.trim(u8, &row, " ").len == 0) {
            blanks += 1;
            longest_blank = @max(longest_blank, blanks);
        } else {
            occupied += 1;
            blanks = 0;
        }
    }
    try check(occupied >= 10 and longest_blank <= 5);
}

pub fn approvalCancel(d: *Driver) !void {
    const a = std.heap.page_allocator;
    const view = try a.create(regular.Screen);
    defer a.destroy(view);
    try d.waitIdle(0);
    var start = d.used;
    try d.send("approval-cancel-seed\r");
    try queuedScreen(d, a, start, &.{"PRIOR-CANCEL-17"});
    try queuedIdle(d, a, start);
    try approvalCancelScreen(d, view);
    try check(view.visible("PRIOR-CANCEL-17"));
    for (0..18) |i| {
        var marker: [32]u8 = undefined;
        try check(view.count(try std.fmt.bufPrint(&marker, "PRIOR-CANCEL-{d:0>2}", .{i})) == 1);
    }

    start = d.used;
    try d.send("approval-cancel-long\r");
    try approvalCancelPreview(d, view, start);
    const history_before = view.history_len;
    const waiting = d.used;
    try d.quiet(2400);
    try check(d.owned);
    const titles = std.mem.count(u8, d.output[waiting..d.used], "Allow once");
    try approvalCancelScreen(d, view);
    try check(titles == 0 and view.history_len == history_before);
    try check(view.count("Allow once") == 1 and view.visible("GHOST-CANCEL-ONLY"));
    try checkApprovalRow(view);
    var visible_prior: usize = 0;
    for (0..18) |i| {
        var marker: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&marker, "PRIOR-CANCEL-{d:0>2}", .{i});
        try check(view.count(text) == 1);
        if (view.visible(text)) visible_prior += 1;
    }
    try check(visible_prior >= 8);
    // The long command's preview is confined to the three rows immediately
    // above the question, rather than becoming a scrollback record.
    for (view.grid[0..view.row], 0..) |row, i| {
        if (std.mem.indexOf(u8, &row, "GHOST-CANCEL-ONLY") != null or
            std.mem.indexOf(u8, &row, "synthetic-step") != null)
            try check(view.row - i <= 3);
    }
    std.debug.print("APPROVAL_CANCEL_WAIT repeated_titles={d}\n", .{titles});
    try d.send("\x04");
    try d.quiet(100);
    try approvalCancelScreen(d, view);
    try checkApprovalRow(view);
    try check(std.mem.indexOf(u8, d.output[waiting..d.used], "Balance:") == null);

    // Standalone ESC: no following byte may mask the parser's 150ms expiry.
    // Escape explicitly denies. The canonical denied tool
    // result is then returned to the model exactly once for its final response.
    start = d.used;
    try d.send("\x1b");
    try queuedScreen(d, a, start, &.{"Approval denied; continuing without execution."});
    try queuedIdle(d, a, start);
    try approvalCancelScreen(d, view);
    try checkApprovalCancelRestored(d, view, "");
    start = d.used;
    try d.send("cancel-live-draft");
    try queuedScreen(d, a, start, &.{"cancel-live-draft"});
    try approvalCancelScreen(d, view);
    try checkApprovalCancelRestored(d, view, "cancel-live-draft");
    start = d.used;
    try d.send("\x15");
    // The composer was already idle with a draft. A fresh idle prompt alone
    // does not acknowledge the clear; wait for the empty text AND cursor.
    const deadline = now() + 15000;
    while (now() < deadline) {
        try d.drain(20);
        if (try d.acknowledgedScreen(start)) |frame| {
            if (composerKind(frame, d.project, "fixture-model", "") == .normal) {
                view.* = frame.*;
                break;
            }
        }
        if (!d.owned) return error.EarlyExit;
    } else return error.QueuedComposerDeadline;
    try checkApprovalCancelRestored(d, view, "");
    std.debug.print("APPROVAL_CANCEL_GATE=verified\n", .{});
}

const approval_marker_content = "owned approval sentinel\n";

fn checkApprovalMarker(init: std.process.Init, project: []const u8) !void {
    const a = init.arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/.ssh/fixture-marker", .{project});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(approval_marker_content.len + 1));
    try check(std.mem.eql(u8, bytes, approval_marker_content));
}

pub fn localCommand(d: *Driver, mode: []const u8, init: std.process.Init, project: []const u8) !void {
    // Do not materialize another large Screen on this history driver's stack.
    errdefer std.debug.print("command PTY acceptance failed\n", .{});
    _ = try d.waitCompletedDraft(0, "");
    const accept = std.mem.eql(u8, mode, "settings-command-accept");
    const deny = std.mem.eql(u8, mode, "settings-command-deny");
    const cancel = std.mem.eql(u8, mode, "settings-command-cancel");
    const timeout = std.mem.eql(u8, mode, "settings-command-timeout");
    const stable = std.mem.eql(u8, mode, "settings-command-stable");
    try check(accept or deny or cancel or timeout or stable);
    const a = init.arena.allocator();
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/.ssh", .{project}, 0);
    if (mkdir(dir, 0o700) != 0) try check(c._errno().* == @backingInt(c.E.EXIST));
    const marker = try std.fmt.allocPrint(a, "{s}/fixture-marker", .{dir});
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = marker, .data = approval_marker_content });
    try checkApprovalMarker(init, project);
    if (stable) {
        var source: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer source.deinit();
        try source.writer.writeAll("  !rm -f .ssh/fixture-marker; touch stable-executed; #");
        for (0..125) |i| try source.writer.print(" synthetic-step-{d}: 中文注释 abcdefghijklmnopqrstuvwxyz", .{i});
        try source.writer.writeByte('\r');
        const submitted = d.used;
        try d.send(source.written());
        try d.waitFrame(submitted, "Allow once");
        const view = try std.heap.page_allocator.create(regular.Screen);
        defer std.heap.page_allocator.destroy(view);
        const ack_before = std.mem.lastIndexOf(u8, d.output[0..d.used], "\x1b[?25h").? + "\x1b[?25h".len;
        view.* = .{ .columns = d.columns };
        try view.replay(d.output[0..ack_before]);
        const history_before = view.history_len;
        try check(view.visible("Allow once"));
        const waiting = d.used;
        try d.quiet(2400);
        try check(d.owned);
        const titles = std.mem.count(u8, d.output[waiting..d.used], "Allow once");
        const ack_after = std.mem.lastIndexOf(u8, d.output[0..d.used], "\x1b[?25h").? + "\x1b[?25h".len;
        view.* = .{ .columns = d.columns };
        try view.replay(d.output[0..ack_after]);
        std.debug.print("APPROVAL_WAIT repeated_titles={d} history_delta={d} visible_titles={d}\n", .{ titles, view.history_len -| history_before, view.count("Allow once") });
        try check(titles == 0 and view.history_len == history_before and view.count("Allow once") == 1);
        try checkApprovalRow(view);
        // An actual scroll still redraws and needs a fresh completed frame;
        // freezing idle animation must not freeze input or approval controls.
        const scrolled = d.used;
        try d.send("\x1b[6~");
        try d.waitFrame(scrolled, "Allow once");
        const denied = d.used;
        try d.send("\x1b[C");
        try d.waitFrame(denied, "\x1b[7m Deny ");
        const answered = d.used;
        try d.send("\r");
        try d.waitIdle(answered);
        try checkApprovalMarker(init, project);
        return;
    }
    // Empty command, paste without a separate Enter, and submit batch tail must not execute.
    if (deny) {
        var start = d.used;
        try d.send("!");
        try d.waitFrame(start, reset_bold ++ spinner_theme.prompt_marker ++ "!" ++ spinner_theme.reset ++ " ");
        const local = (try d.acknowledgedScreen(start)) orelse return error.MissingPrompt;
        const p = promptParts(&local.grid[local.row], d.project, d.columns) orelse return error.MissingPrompt;
        try check(p.mode == .local and exactDraft(local, p.editor, "", 0));
        start = d.used;
        try d.send("\r");
        try d.waitIdle(start);
        start = d.used;
        try d.send("\x1b[200~!touch pasted\n\x1b[201~");
        try d.quiet(150);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Allow once") == null);
        try d.send("\x15");
        try d.quiet(100);
    }
    // The rm operation targets the owned relative sentinel and deliberately
    // exercises mandatory approval.
    const command = if (accept) "printf 'OUT\\n'; printf 'ERR\\n' >&2; touch marker; rm -f .ssh/fixture-marker; exit 7" else if (deny) "rm -f .ssh/fixture-marker; touch denied" else "rm -f .ssh/fixture-marker; sleep 30 & echo $! > child; touch started; wait";
    var line: [256]u8 = undefined;
    const start = d.used;
    // Prefix whitespace follows the same dispatch semantics as the composer.
    try d.send(try std.fmt.bufPrint(&line, "  !{s}\r", .{command}));
    // Both command preview and approval must belong to a completed new frame.
    try d.waitFrame(start, command);
    try d.waitFrame(start, "Allow once");
    // Allow once is the default. Deny/cancel paths explicitly move or abort.
    if (deny) {
        const selected = d.used;
        try d.send("\x1b[C");
        try d.waitFrame(selected, "\x1b[7m Deny ");
    } else if (!cancel) {
        try d.waitFrame(start, "\x1b[30;48;5;180m Allow once ");
    }
    const answered = d.used;
    try d.send("\r");
    if (cancel) {
        try d.quiet(200);
        try d.send("\x1b");
        try d.waitText(answered, "Task canceled");
    }
    // A command result can be visible one frame before input returns to
    // the idle composer. Wait for that result first, then verify the editor.
    if (accept) try d.waitFrame(answered, "Command exited with status 7");
    if (timeout) try d.waitFrame(answered, "Command timed out");
    try d.waitIdle(answered);
    const after_choice = d.output[answered..d.used];
    try check(std.mem.find(u8, after_choice, "Allowed once") == null and std.mem.find(u8, after_choice, "Request denied") == null);
    if (deny) try check(std.mem.find(u8, after_choice, "\x1b[38;5;186m!") != null);
    if (accept) {
        // These labels do not occur in the command preview. They prove that
        // actual local output is visible before any subsequent inference.
        // Do not confuse OUT/ERR in the quoted command preview with actual
        // decoded stream lines. Keep the large screen off the driver's stack.
        const view = try std.heap.page_allocator.create(regular.Screen);
        defer std.heap.page_allocator.destroy(view);
        view.* = .{ .columns = d.columns };
        try view.replay(d.output[0..d.used]);
        var stdout_line = false;
        var stderr_line = false;
        for (0..view.history_len + view.grid.len) |i| {
            const row = if (i < view.history_len) &view.history[i] else &view.grid[i - view.history_len];
            const value = std.mem.trim(u8, row, " \t");
            stdout_line = stdout_line or std.mem.eql(u8, value, "OUT");
            stderr_line = stderr_line or std.mem.eql(u8, value, "ERR");
        }
        try check(stdout_line and stderr_line);
        try check(view.count("stdout:") == 0 and view.count("stderr:") == 0 and view.count("output encoding:") == 0 and view.count("exit: 0") == 0);
        // Exactly one explicit subsequent inference; the mock validates the
        // preceding canonical bash call/result, including streams and exit 7.
        const normal = d.used;
        try d.send("command-normal-proof\r");
        try d.waitText(normal, "command-pair-verified");
        try d.waitIdle(normal);
    }
    if (deny) {
        try checkApprovalMarker(init, project);
        const batch = d.used;
        try d.send("!rm -f .ssh/fixture-marker; touch batch-first\r!touch batch-tail\r");
        try d.waitFrame(batch, "Allow once");
        const rejected = d.used;
        try d.send("\x1b[C");
        try d.waitFrame(rejected, "\x1b[7m Deny ");
        const denied = d.used;
        try d.send("\r");
        try d.waitIdle(denied);
        try d.quiet(150);
        // The asynchronous denial may redraw the SAME permission while its
        // receipt is pending. It must never create another permission or run
        // the second command in the read batch (also checked by the Node owner).
        const settled = (try d.acknowledgedScreen(rejected)) orelse return error.AcceptanceFailed;
        if (settled.visible("Allow once")) std.debug.print("denial title still visible\n", .{});
        try check(!settled.visible("Allow once") and !settled.visible("batch-tail"));
        try checkApprovalMarker(init, project);
    }
}
