//! Settings, model gates, progress indicators and Git review.
const pty_driver = @import("pty_driver.zig");
const Driver = pty_driver.Driver;
const FrameScanner = pty_driver.FrameScanner;
const ProgressRange = pty_driver.ProgressRange;
const access = pty_driver.access;
const c = pty_driver.c;
const check = pty_driver.check;
const checkPrompt = pty_driver.checkPrompt;
const composerKind = pty_driver.composerKind;
const exactDraft = pty_driver.exactDraft;
const frame_ack = pty_driver.frame_ack;
const now = pty_driver.now;
const promptParts = pty_driver.promptParts;
const regular = pty_driver.regular;
const required = pty_driver.required;
const settingsColorFrame = pty_driver.settingsColorFrame;
const spinner_theme = pty_driver.spinner_theme;
const std = pty_driver.std;

pub fn settingsColor(d: *Driver, start: usize, level: []const u8) !void {
    return settingsColorRange(d, start, level, .low);
}

pub fn settingsColorRange(d: *Driver, start: usize, level: []const u8, range: ProgressRange) !void {
    // The launcher can ACK a bare idle prompt before its selection arrives.
    // At startup, wait for the configured composer before checking its colors.
    if (start == 0) try d.waitAuthSettlement(0, "fixture-model", level);
    const view = (try d.acknowledgedScreen(start)) orelse return error.SettingsColorMismatch;
    if (composerKind(view, d.project, "fixture-model", level) == .none) return error.SettingsColorMismatch;
    if (d.effort_witness_start == start) if (d.effort_witness) |frame| {
        // In the expiry fallback this is the actual effort frame, not a later
        // ordinary status frame or unrelated earlier occurrence of the color.
        var buffer: [96]u8 = undefined;
        const tone = spinner_theme.effortColor(@import("../presentation/activity.zig").ReasoningEffort.fromName(level));
        const status = try std.fmt.bufPrint(&buffer, "{s}Thinking: {s}", .{ tone, level });
        const raw = d.output[frame.begin..frame.end];
        if (std.mem.indexOf(u8, raw, status) != null and try settingsColorFrame(raw, level, d.project, range)) return;
        return error.SettingsColorMismatch;
    };

    const ack = std.mem.lastIndexOf(u8, d.output[0..d.used], frame_ack).?;
    const bytes = d.output[0 .. ack + frame_ack.len];
    var scanner = try FrameScanner.init(d.columns);
    defer scanner.deinit();
    var latest_color: ?bool = null;
    while (try scanner.next(bytes)) |frame| {
        if (!frame.complete or frame.begin < start or composerKind(scanner.view, d.project, "fixture-model", level) == .none) continue;
        const raw = bytes[frame.begin..frame.end];
        // A sparse frame may not repaint the footer at all. Preserve the last
        // validated footer repaint, but never an unacknowledged raw match.
        if (std.mem.indexOf(u8, raw, "fixture-model") != null) latest_color = try settingsColorFrame(raw, level, d.project, range);
    }
    if (latest_color orelse false) return;
    return error.SettingsColorMismatch;
}

/// Each input waits for a new completed frame; sparse diffs need not reprint
/// unchanged labels. Assertions below inspect the replayed owned screen.
fn settingsKey(d: *Driver, bytes: []const u8) !void {
    const start = d.used;
    d.settings_key_start = start;
    try d.send(bytes);
    try d.waitFrame(start, "\x1b[?25l");
}

fn settingsValues(d: *Driver, compaction: []const u8) !void {
    var buffer: [100]u8 = undefined;
    const selected = try std.fmt.bufPrint(&buffer, "> Auto compaction   {s}", .{compaction});
    const until = now() + 10000;
    while (now() < until) {
        try d.drain(20);
        if (try d.acknowledgedScreen(d.settings_key_start)) |view| {
            if (view.visible(selected)) return;
        }
        if (!d.owned) return error.EarlyExit;
    }
    // Never print terminal captures, model labels or keys in diagnostics.
    return error.SettingsValueFrameTimeout;
}

// The Node owner checks config.json CAS persistence and ignored legacy files.
// Root rows are owner-published settings; no model submenu exists here.
pub fn globalSettings(d: *Driver, mode: []const u8) !void {
    const off = std.mem.eql(u8, mode, "settings-global-off");
    const on = std.mem.eql(u8, mode, "settings-global-on");
    const verify = std.mem.eql(u8, mode, "settings-global-verify");
    const absent = std.mem.eql(u8, mode, "settings-global-unconfigured");
    const native = std.mem.eql(u8, mode, "settings-global-native");
    try check(off or on or verify or absent or native);
    try d.waitIdle(0);
    try settingsKey(d, "/settings\r");
    const before = if (on) "off" else "on";
    const after = if (off) "off" else "on";
    try settingsValues(d, before);
    if (off or on) {
        try settingsKey(d, "\r");
        try settingsValues(d, after);
    }
    try settingsKey(d, "\x1b[B");
    const next = try d.screen();
    try check(next.visible("> Command timeout"));
    try settingsKey(d, "\x1b[A");
    try settingsValues(d, after);
    // Left returns to the root command list with settings selected. Tab
    // completes it, and a separately acknowledged Enter opens it again.
    try settingsKey(d, "\x1b[D");
    const root = try d.screen();
    try check(root.visible("> /settings") and root.visible("/model") and !root.visible("Auto compaction"));
    try settingsKey(d, "\t");
    const completed = try d.screen();
    try check(completed.visible("/settings") and !completed.visible("Global settings"));
    try settingsKey(d, "\r");
    try settingsValues(d, after);
    const start = d.used;
    try d.send("\x1b");
    try d.waitIdle(start);
    const closed = try d.screen();
    try check(!closed.visible("Auto compaction") and !closed.visible("Command timeout"));
    // Reopening checks the owner's published values after Esc, not UI intent.
    try settingsKey(d, "/settings\r");
    try settingsValues(d, after);
    const close_start = d.used;
    try d.send("\x1b");
    try d.waitIdle(close_start);
}

// Screens are large: keep these extra acceptance helpers off the main stack.
fn settingsScreen(d: *Driver, a: std.mem.Allocator, required_text: []const []const u8, hidden: []const []const u8) !void {
    const view = try a.create(regular.Screen);
    defer a.destroy(view);
    // A bare Escape has an ambiguity deadline. An animation/metadata frame
    // can ACK before that deadline without having processed the key. Require
    // the intended CURRENT complete screen, not just an arbitrary new ACK.
    const until = now() + 10000;
    while (now() < until) {
        try d.drain(20);
        const raw = d.output[0..d.used];
        const ack = std.mem.lastIndexOf(u8, raw, "\x1b[?25h") orelse continue;
        view.* = .{ .columns = d.columns };
        try view.replay(raw[0 .. ack + "\x1b[?25h".len]);
        var matches = true;
        for (required_text) |needle| matches = matches and view.visible(needle);
        for (hidden) |needle| matches = matches and !view.visible(needle);
        if (matches) return;
        if (!d.owned) return error.EarlyExit;
    }
    return error.SettingsScreenDeadline;
}

// Image selection owns separate ACKed gates; no timer stands in for a save.
fn imageModelGate(d: *Driver, a: std.mem.Allocator, project: []const u8, name: []const u8) !void {
    const path = try a.dupeSentinel(u8, try std.fmt.allocPrint(a, "{s}/image-model-release-{s}", .{ project, name }), 0);
    try check(access(path, 0) == -1 and c._errno().* == @backingInt(c.E.NOENT));
    std.debug.print("IMAGE_MODEL_GATE={s}\n", .{name});
    const until = now() + 10000;
    while (now() < until) {
        if (access(path, 0) == 0) return;
        try check(c._errno().* == @backingInt(c.E.NOENT));
        try d.drain(20);
        if (!d.owned) return error.EarlyExit;
    }
    return error.ImageModelGateTimeout;
}

// Match an actual candidate row, not a raw byte echo or an entry in scrollback.
// The oracle has the full object ID; the UI is free to choose an abbreviation.
fn reviewGitCandidate(view: *const regular.Screen, expected: []const u8, selected: bool) ?usize {
    const sep = std.mem.indexOfScalar(u8, expected, ' ') orelse return null;
    for (view.grid[0..view.rows], 0..) |line, i| {
        const text = std.mem.trim(u8, &line, " ");
        if (std.mem.startsWith(u8, text, "> ") != selected) continue;
        const label = if (selected) text[2..] else text;
        const end = std.mem.indexOfScalar(u8, label, ' ') orelse continue;
        if (end == 12 and end < sep and std.mem.startsWith(u8, expected[0..sep], label[0..end]) and
            std.mem.eql(u8, label[end..], expected[sep..])) return i;
    }
    return null;
}

pub fn reviewGit(d: *Driver, init: std.process.Init, mode: []const u8) !void {
    const latest = try required(init, "REVIEW_LATEST");
    const merge = try required(init, "REVIEW_MERGE");
    const root = try required(init, "REVIEW_ROOT");
    const opened = d.used;
    try d.send("/review git\r");
    const until = now() + 10000;
    const view = while (now() < until) {
        try d.drain(20);
        if (try d.acknowledgedScreen(opened)) |v| {
            if (reviewGitCandidate(v, latest, true) != null and reviewGitCandidate(v, merge, false) != null and
                reviewGitCandidate(v, root, false) != null) break v;
        }
        if (!d.owned) return error.EarlyExit;
    } else return error.MissingRecentCommitsMenu;
    const top = reviewGitCandidate(view, latest, true).?;
    const middle = reviewGitCandidate(view, merge, false).?;
    const bottom = reviewGitCandidate(view, root, false).?;
    try check(top + 1 == middle and middle < bottom);
    // Copy rows before polling again: acknowledgedScreen reuses its scratch.
    // The side branch may also be listed; both git log and first-parent views
    // must land on the same root and submit the same full object identity.
    const a = init.arena.allocator();
    var labels: std.ArrayList([]const u8) = .empty;
    for (view.grid[top .. bottom + 1], 0..) |line, i| {
        const text = std.mem.trim(u8, &line, " ");
        const label = if (i == 0) text[2..] else text;
        try labels.append(a, try std.fmt.allocPrint(a, "> {s}", .{label}));
    }
    try reviewGitMove(d, "\x1b[B", labels.items[1]);
    try reviewGitMove(d, "\x1b[A", labels.items[0]);
    if (std.mem.eql(u8, mode, "review-git-cancel")) {
        var closed = d.used;
        try d.send("\x1b");
        // The idle composer also exists under an open picker. A frame
        // arriving during ESC disambiguation cannot prove the menu closed.
        const deadline = now() + 10000;
        while (true) {
            try d.waitIdleUntil(closed, deadline);
            const idle = (try d.acknowledgedScreen(closed)) orelse return error.MissingIdleFrame;
            for (labels.items) |row| {
                if (idle.visible(row[2..])) break;
            } else return;
            closed = d.used;
        }
    }
    const target: usize = if (std.mem.eql(u8, mode, "review-git-root")) labels.items.len - 1 else 1;
    for (labels.items[1 .. target + 1]) |row| try reviewGitMove(d, "\x1b[B", row);
    const confirmed = d.used;
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try required(init, "REVIEW_CONFIRMING"), .data = "" });
    try d.send("\r");
    const answer = "review-fixture-complete";
    try d.waitText(confirmed, answer);
    const at = std.mem.indexOf(u8, d.output[confirmed..d.used], answer).?;
    try d.waitIdle(confirmed + at + answer.len);
    // Inspect the settled body, not the typed command or the commit picker.
    const idle = (try d.acknowledgedScreen(confirmed)) orelse return error.MissingIdleFrame;
    var cards: usize = 0;
    var answers: usize = 0;
    for (0..idle.history_len + idle.row) |i| {
        const line = if (i < idle.history_len) &idle.history[i] else &idle.grid[i - idle.history_len];
        const text = std.mem.trim(u8, line, " ");
        if (std.mem.eql(u8, text, "/review git")) cards += 1;
        if (std.mem.eql(u8, text, answer)) {
            try check(cards == 1);
            answers += 1;
        }
    }
    try check(cards == 1 and answers == 1);
    const stream = d.output[confirmed..d.used];
    for ([_][]const u8{ "请审查从所选", "触发条件", "不要换用其他提交" }) |fragment|
        try check(std.mem.indexOf(u8, stream, fragment) == null);
}

fn reviewGitMove(d: *Driver, key: []const u8, selected: []const u8) !void {
    const start = d.used;
    try d.send(key);
    try d.waitVisibleFrame(start, selected);
}

fn checkImagePrompt(d: *Driver, start: usize) !void {
    const view = (try d.acknowledgedScreen(start)) orelse return error.MissingIdleFrame;
    try checkPrompt(d, view, "fixture-main", .idle, "");
}

pub fn imageModel(d: *Driver, init: std.process.Init, project: []const u8) !void {
    const a = init.arena.allocator();
    try d.waitIdle(0);
    var start = d.used;
    try d.send("image-warmup-history-private-marker\r");
    try d.waitText(start, "image-warmup-answer");
    try d.waitIdle(start);
    try checkImagePrompt(d, start);
    try settingsKey(d, "/settings\r");
    // Resolve the Settings root by label and wait for every navigation ACK.
    try settingsValueSelect(d, a, "Image model");
    try settingsScreen(d, a, &.{ "> Image model", "Image model       Off" }, &.{});
    try settingsKey(d, "\r");
    try settingsScreen(d, a, &.{ "> Off", "aux/deepseek-flash", "Search> " }, &.{ "primary/fixture-main", "locked/deepseek-flash", "aux/not-image" });
    try imageModelGate(d, a, project, "opened");
    try settingsKey(d, "aux/deepseek-flash");
    try settingsScreen(d, a, &.{"> aux/deepseek-flash"}, &.{});
    try settingsKey(d, "\x1b");
    try settingsScreen(d, a, &.{"> Image model"}, &.{"Search> "});
    try imageModelGate(d, a, project, "canceled");
    try settingsKey(d, "\r");
    try settingsKey(d, "aux/deepseek-flash");
    try settingsScreen(d, a, &.{"> aux/deepseek-flash"}, &.{});
    try settingsKey(d, "\r");
    try settingsScreen(d, a, &.{ "> Image model", "aux/deepseek-flash" }, &.{"Search> "});
    try imageModelGate(d, a, project, "selected");
    start = d.used;
    try d.send("\x1b");
    try d.waitIdle(start);
    // The legacy show_reported_usage setting must not restore a footer row
    // when the decorated composer returns after closing Settings.
    try checkImagePrompt(d, start);
    start = d.used;
    try d.send("image-normal-task-private-marker\r");
    try d.waitFrame(start, "image-tool-result-verified");
    try d.waitIdle(start);
    try settingsKey(d, "/settings\r");
    try settingsValueSelect(d, a, "Image model");
    try settingsScreen(d, a, &.{"> Image model"}, &.{});
    try settingsKey(d, "\r");
    try settingsKey(d, "\x15Off");
    try settingsScreen(d, a, &.{"> Off"}, &.{"aux/deepseek-flash"});
    try settingsKey(d, "\r");
    try settingsScreen(d, a, &.{ "> Image model", "Image model       Off" }, &.{"Search> "});
    try imageModelGate(d, a, project, "off");
    start = d.used;
    try d.send("\x1b");
    try d.waitIdle(start);
    try checkImagePrompt(d, start);
    // A subsequent explicit request proves Off actually removes the tool.
    start = d.used;
    try d.send("image-off-proof\r");
    try d.waitFrame(start, "image-off-verified");
    try d.waitIdle(start);
}

// Shared request-timeout and main-preference journey through owner-published rows.
fn settingsValueGate(d: *Driver, a: std.mem.Allocator, project: []const u8, name: []const u8) !void {
    const raw = try std.fmt.allocPrint(a, "{s}/settings-values-release-{s}", .{ project, name });
    defer a.free(raw);
    const path = try a.dupeSentinel(u8, raw, 0);
    defer a.free(path);
    try check(access(path, 0) == -1 and c._errno().* == @backingInt(c.E.NOENT));
    std.debug.print("SETTINGS_VALUES_GATE={s}\n", .{name});
    const until = now() + 5000;
    while (now() < until) {
        if (access(path, 0) == 0) return;
        try check(c._errno().* == @backingInt(c.E.NOENT));
        try d.drain(5);
        if (!d.owned) return error.EarlyExit;
    }
    return error.SettingsValueGateTimeout;
}

// Bounded candidate navigation, not fixed preset indices: current custom values
// may insert another row. Heap screen avoids inflating the acceptance stack.
fn settingsValueSelect(d: *Driver, a: std.mem.Allocator, label: []const u8) !void {
    const needle = try std.fmt.allocPrint(a, "> {s}", .{label});
    defer a.free(needle);
    const view = try a.create(regular.Screen);
    defer a.destroy(view);
    for (0..12) |_| {
        view.* = .{ .columns = d.columns };
        try view.replay(d.output[0..d.used]);
        if (view.visible(needle)) return;
        try settingsKey(d, "\x1b[B");
    }
    return error.SettingsValueCandidateMissing;
}

fn settingsValueMenuOrder(d: *Driver, a: std.mem.Allocator, labels: []const []const u8) !void {
    for (labels) |label| {
        const selected = try std.fmt.allocPrint(a, "> {s}", .{label});
        defer a.free(selected);
        try settingsScreen(d, a, &.{selected}, &.{});
        try settingsKey(d, "\x1b[B");
    }
}

fn settingsValueOpen(d: *Driver, a: std.mem.Allocator, label: []const u8) !void {
    try settingsValueSelect(d, a, label);
    try settingsKey(d, "\r");
}

fn settingsValueChoose(d: *Driver, a: std.mem.Allocator, label: []const u8, parent: []const u8) !void {
    try settingsValueOpen(d, a, label);
    const selected = try std.fmt.allocPrint(a, "> {s}", .{parent});
    defer a.free(selected);
    try settingsScreen(d, a, &.{selected}, &.{"Custom ("});
}

// Node validates the saved whole JSON and request counts before releasing
// each owned gate. Marker emission follows a complete replayed UI frame.
fn settingsProxyGate(d: *Driver, a: std.mem.Allocator, project: []const u8, name: []const u8) !void {
    const path = try a.dupeSentinel(u8, try std.fmt.allocPrint(a, "{s}/settings-proxy-release-{s}", .{ project, name }), 0);
    try check(access(path, 0) == -1 and c._errno().* == @backingInt(c.E.NOENT));
    std.debug.print("SETTINGS_PROXY_GATE={s}\n", .{name});
    const until = now() + 10000;
    while (now() < until) {
        if (access(path, 0) == 0) return;
        try check(c._errno().* == @backingInt(c.E.NOENT));
        try d.drain(20);
        if (!d.owned) return error.EarlyExit;
    }
    return error.SettingsProxyGateTimeout;
}

/// Exact row state from one complete acknowledged frame. The query composer
/// also echoes the model text, so only a row carrying its own inline checkbox
/// can prove the owner-published membership; an arbitrary new frame cannot.
fn settingsProxyState(d: *Driver, a: std.mem.Allocator, model: []const u8, checked: bool) !void {
    const view = try a.create(regular.Screen);
    defer a.destroy(view);
    const box = if (checked) "[x]" else "[ ]";
    const opposite = if (checked) "[ ]" else "[x]";
    const until = now() + 10000;
    while (now() < until) {
        try d.drain(20);
        const raw = d.output[0..d.used];
        if (std.mem.lastIndexOf(u8, raw, "\x1b[?25h")) |ack| {
            view.* = .{ .columns = d.columns };
            try view.replay(raw[0 .. ack + "\x1b[?25h".len]);
            var found: ?usize = null;
            var total: usize = 0;
            for (0..view.history_len + view.grid.len) |i| {
                const line = if (i < view.history_len) &view.history[i] else &view.grid[i - view.history_len];
                if (std.mem.indexOf(u8, line, model) == null) continue;
                if (std.mem.indexOf(u8, line, "[ ]") == null and std.mem.indexOf(u8, line, "[x]") == null) continue;
                total += 1;
                found = i;
            }
            if (total == 1) {
                const line = if (found.? < view.history_len) &view.history[found.?] else &view.grid[found.? - view.history_len];
                if (std.mem.indexOf(u8, line, box) != null and std.mem.indexOf(u8, line, opposite) == null) return;
            }
        }
        if (!d.owned) return error.EarlyExit;
    }
    return error.SettingsProxyStateDeadline;
}

/// Replace the child search query instead of assuming an unfiltered window.
/// Clearing and typing share one input batch: an already empty query still
/// needs no separate frame of its own.
fn settingsProxySearch(d: *Driver, a: std.mem.Allocator, query: []const u8) !void {
    try settingsKey(d, try std.fmt.allocPrint(a, "\x15{s}", .{query}));
}

// Proxy allowlist: read-only without root.proxy, otherwise one acknowledged
// per-row save that keeps the submenu open. Every write needs its own fresh
// complete frame; the same input batch may not toggle twice.
pub fn settingsProxy(d: *Driver, init: std.process.Init, mode: []const u8, project: []const u8) !void {
    const a = init.arena.allocator();
    const configured = std.mem.eql(u8, mode, "settings-proxy-configured");
    try check(configured or std.mem.eql(u8, mode, "settings-proxy-unconfigured"));
    try d.waitIdle(0);
    // Unsubmitted management drafts stay ordinary editable text: the exact
    // draft is visible in the composer, no hidden-arguments placeholder is
    // substituted, and nothing runs because Enter is never sent.
    try settingsKey(d, "/");
    try settingsKey(d, " "); // Separate key, after the slash menu frame.
    const slash_suffix = try std.fmt.allocPrint(a, "@{s}> / ", .{std.fs.path.basename(project)});
    try settingsScreen(d, a, &.{slash_suffix}, &.{"command arguments hidden"});
    const slash_screen = try d.screen();
    const slash_row = &slash_screen.grid[slash_screen.row];
    const p = promptParts(slash_row, d.project, d.columns) orelse return error.SlashDraftMissing;
    try check(p.mode == .idle and exactDraft(slash_screen, p.editor, "/ ", 2));
    try settingsKey(d, "\x15");
    for ([_][]const u8{ "/new ", "/resume " }) |draft| {
        const visible = std.mem.trimEnd(u8, draft, " \t\r\n");
        try settingsKey(d, draft);
        try settingsScreen(d, a, &.{visible}, &.{"command arguments hidden"});
        const view = try d.screen();
        const composer = &view.grid[view.row];
        const parts = promptParts(composer, d.project, d.columns) orelse return error.SlashDraftMissing;
        try check(parts.mode == .idle and exactDraft(view, parts.editor, draft, draft.len));
        try check(std.mem.indexOf(u8, composer, "command arguments hidden") == null);
        try settingsKey(d, "\x15");
    }
    try settingsKey(d, "/settings\r");
    // A batched command plus Enter may be processed in one read; require the
    // replayed Settings root before sending navigation keys.
    try settingsScreen(d, a, &.{ "> Auto compaction", "Command timeout" }, &.{});
    try settingsValueSelect(d, a, "Proxy");
    try settingsScreen(d, a, &.{ "> Proxy", "Auto compaction" }, &.{});
    try settingsKey(d, "\r");
    if (configured) {
        // Proxy opens the second level on Address. Its editor is prefilled
        // with the saved endpoint; an abandoned draft writes nothing.
        try settingsScreen(d, a, &.{ "> Address", "Models" }, &.{ "Search> ", "Address> " });
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Address> ", "127.0.0.1:8888" }, &.{});
        try settingsKey(d, "\x1510.9.9.9:1");
        try settingsScreen(d, a, &.{ "Address> ", "10.9.9.9:1" }, &.{});
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{ "> Address", "127.0.0.1:8888" }, &.{ "Address> ", "10.9.9.9:1" });
        try settingsProxyGate(d, a, project, "address-canceled");
        // One complete frame for the edited endpoint authorizes exactly one
        // save; the preserved member list keeps its single entry.
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Address> ", "127.0.0.1:8888" }, &.{});
        try settingsKey(d, "\x15127.0.0.2:9999");
        try settingsScreen(d, a, &.{ "Address> ", "127.0.0.2:9999" }, &.{});
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "> Address", "127.0.0.2:9999", "1 selected" }, &.{"Address> "});
        try settingsProxyGate(d, a, project, "address-changed");
        // Models opens the existing multi-select list from the second level.
        try settingsValueSelect(d, a, "Models");
        try settingsScreen(d, a, &.{"> Models"}, &.{"Address> "});
        try settingsKey(d, "\r");
        // The pre-existing allowlist entry stays checked on open.
        try settingsProxyState(d, a, "zen/fixture-zen/model-x", true);
        try settingsProxyGate(d, a, project, "opened");
        // A declared alias without a resolvable local credential is not a
        // candidate: filtering to it offers no saveable row and Enter is inert.
        try settingsProxySearch(d, a, "ghost/Case-Model");
        try settingsScreen(d, a, &.{"No matching models"}, &.{});
        try d.send("\r");
        try d.quiet(40);
        try settingsScreen(d, a, &.{"No matching models"}, &.{"[x]"});
        try settingsProxyGate(d, a, project, "unlogged");
        // One batch with two Enters toggles exactly once and stays in the menu.
        try settingsProxySearch(d, a, "native/family/native-review");
        try settingsProxyState(d, a, "native/family/native-review", false);
        try settingsKey(d, "\r\r");
        try settingsProxyState(d, a, "native/family/native-review", true);
        try settingsProxyGate(d, a, project, "native-added");
        // Second literal-key model: raw ID keeps its inner slash and upper case.
        try settingsProxySearch(d, a, "go/Repo/Model-X");
        try settingsProxyState(d, a, "go/Repo/Model-X", false);
        try settingsKey(d, "\r");
        try settingsProxyState(d, a, "go/Repo/Model-X", true);
        try settingsProxyGate(d, a, project, "added");
        // Left leaves the list for the second level, Esc leaves Models for the
        // root row that owns it; each step keeps its owning selection.
        try settingsKey(d, "\x1b[D");
        try settingsScreen(d, a, &.{"> Models"}, &.{"Search> "});
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{ "> Proxy", "Auto compaction" }, &.{"Search> "});
        try settingsProxyGate(d, a, project, "root-return");
        // Reopen lands on Address; Models then opens the list again.
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{"> Address"}, &.{"Address> "});
        try settingsValueSelect(d, a, "Models");
        try settingsKey(d, "\r");
        // A full reopen does not keep all three targets inside the bounded
        // window, so each membership proof starts from its own search query.
        try settingsProxySearch(d, a, "zen/fixture-zen/model-x");
        try settingsProxyState(d, a, "zen/fixture-zen/model-x", true);
        try settingsProxySearch(d, a, "native/family/native-review");
        try settingsProxyState(d, a, "native/family/native-review", true);
        try settingsProxySearch(d, a, "go/Repo/Model-X");
        try settingsProxyState(d, a, "go/Repo/Model-X", true);
        try settingsProxyGate(d, a, project, "reopened");
        // Uncheck one row; the preserved entry and the other addition stay.
        try settingsProxySearch(d, a, "go/Repo/Model-X");
        try settingsProxyState(d, a, "go/Repo/Model-X", true);
        try settingsKey(d, "\r");
        try settingsProxyState(d, a, "go/Repo/Model-X", false);
        try settingsProxySearch(d, a, "native/family/native-review");
        try settingsProxyState(d, a, "native/family/native-review", true);
        try settingsProxySearch(d, a, "zen/fixture-zen/model-x");
        try settingsProxyState(d, a, "zen/fixture-zen/model-x", true);
        try settingsProxyGate(d, a, project, "removed");
        // Escape from the list lands on Models; Enter reopens the same list.
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{"> Models"}, &.{"Search> "});
        try settingsKey(d, "\r");
        // Same bounded window after reopen: search each target before proving
        // its checked state from a complete frame.
        try settingsProxySearch(d, a, "native/family/native-review");
        try settingsProxyState(d, a, "native/family/native-review", true);
        try settingsProxySearch(d, a, "go/Repo/Model-X");
        try settingsProxyState(d, a, "go/Repo/Model-X", false);
        try settingsProxySearch(d, a, "zen/fixture-zen/model-x");
        try settingsProxyState(d, a, "zen/fixture-zen/model-x", true);
        try settingsProxyGate(d, a, project, "persisted");
        // The list itself returns to Models before the shared root Escape.
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{"> Models"}, &.{"Search> "});
        // Models is a second level; one more Escape reaches the root row that
        // owns it, so both branches leave from the same screen.
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{ "> Proxy", "Auto compaction" }, &.{"Search> "});
    } else {
        // Models is the blocked child: opening without root.proxy shows the
        // address guidance, and Enter must not guess or write an endpoint.
        try settingsValueSelect(d, a, "Models");
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Set Proxy", "Address first. Esc goes back.", "[ ]" }, &.{ "Enter toggle", "[x]" });
        try settingsProxyGate(d, a, project, "opened");
        try d.send("\r");
        try d.quiet(50);
        try settingsScreen(d, a, &.{ "Set Proxy", "Address first. Esc goes back." }, &.{ "Enter toggle", "[x]" });
        try settingsProxyGate(d, a, project, "unconfigured");
        // An invalid port never lands: the editor keeps its draft and the
        // submenu keeps the unconfigured row underneath.
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{"> Models"}, &.{"Search> "});
        try settingsValueSelect(d, a, "Address");
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Address> ", "Not configured" }, &.{});
        try settingsKey(d, "127.0.0.1:0");
        try settingsScreen(d, a, &.{ "Address> ", "127.0.0.1:0" }, &.{});
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Invalid proxy address", "Address> " }, &.{});
        try settingsProxyGate(d, a, project, "invalid");
        // A visible, fully acknowledged address is the first savable state.
        try settingsKey(d, "\x15127.0.0.1:8888");
        try settingsScreen(d, a, &.{ "Address> ", "127.0.0.1:8888" }, &.{});
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "> Address", "127.0.0.1:8888" }, &.{"Address> "});
        try settingsProxyGate(d, a, project, "address-saved");
        // The saved endpoint makes the very first toggle savable.
        try settingsValueSelect(d, a, "Models");
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Search> ", "Enter toggle" }, &.{"Address first. Esc goes back."});
        try settingsProxySearch(d, a, "zen/fixture-zen/model-x");
        try settingsProxyState(d, a, "zen/fixture-zen/model-x", false);
        try settingsKey(d, "\r");
        try settingsProxyState(d, a, "zen/fixture-zen/model-x", true);
        try settingsProxyGate(d, a, project, "member-added");
        // Empty input disables the proxy through the same acknowledged save.
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{"> Models"}, &.{"Search> "});
        try settingsValueSelect(d, a, "Address");
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "Address> ", "127.0.0.1:8888" }, &.{});
        // The submenu row behind still prints the saved endpoint, so only the
        // cleared composer's own completed frame may authorize the save. The
        // offset must predate the Ctrl-U send: settingsKey already pumps that
        // frame to completion, so a later offset can never see a frame start.
        const erased = d.used;
        try settingsKey(d, "\x15");
        try d.waitFrame(erased, "");
        const empty = try d.screen();
        try check(std.mem.startsWith(u8, &empty.grid[empty.row], "Address> "));
        try check(std.mem.indexOf(u8, &empty.grid[empty.row], "127.0.0.1:8888") == null);
        try settingsKey(d, "\r");
        try settingsScreen(d, a, &.{ "> Address", "Not configured" }, &.{"Address> "});
        try settingsProxyGate(d, a, project, "cleared");
        // Esc leaves the second level for the root row, which now reports the
        // removed endpoint instead of a stale host:port.
        try settingsKey(d, "\x1b");
        try settingsScreen(d, a, &.{ "> Proxy", "Not configured", "Auto compaction" }, &.{"Address> "});
        try settingsProxyGate(d, a, project, "reopened");
    }
    // Both branches end on the Settings root with Proxy selected: one Escape
    // closes Settings and needs its own acknowledged screen.
    try settingsScreen(d, a, &.{ "> Proxy", "Auto compaction" }, &.{"Search> "});
    const start = d.used;
    try d.send("\x1b");
    try d.waitIdle(start);
    const closed = try d.screen();
    try check(!closed.visible("Auto compaction") and !closed.visible("Search> "));
}

pub fn settingsValuesJourney(d: *Driver, init: std.process.Init, project: []const u8) !void {
    const a = init.arena.allocator();
    try d.waitIdle(0);
    var start = d.used;
    try d.send("values-warmup-private-marker\r");
    try d.waitText(start, "values-warmup-answer");
    try d.waitIdle(start);
    try settingsKey(d, "/settings\r");
    try settingsScreen(d, a, &.{ "> Auto compaction", "Command timeout", "Request timeout", "Image model" }, &.{ "Low-price input", "Output limit", "Task timeout", "Context" });
    try settingsValueMenuOrder(d, a, &.{ "Auto compaction", "Command timeout", "Request timeout", "Image model", "Proxy", "Suggestion model" });
    // Down from the last row wraps directly to the first.
    try settingsScreen(d, a, &.{"> Auto compaction"}, &.{"Context"});
    try settingsValueGate(d, a, project, "opened");
    try settingsValueOpen(d, a, "Auto compaction"); // Boolean toggle, no numeric picker.
    try settingsScreen(d, a, &.{ "> Auto compaction", "Auto compaction   off" }, &.{});
    try settingsValueGate(d, a, project, "compaction");

    try settingsValueOpen(d, a, "Command timeout");
    try settingsScreen(d, a, &.{ "> 123.456 s (current)", "Custom (s)..." }, &.{});
    try settingsValueGate(d, a, project, "current");
    try settingsValueOpen(d, a, "Custom (s)...");
    try settingsScreen(d, a, &.{ "Custom: _ s", "up to 3 decimals", "Enter stages" }, &.{});
    // Invalid candidates may intentionally have no confirmable ACK and emit
    // no new frame on Enter. Observe the existing screen, not waitFrame.
    try d.send("\r");
    try d.quiet(30);
    try settingsScreen(d, a, &.{"Custom: _ s"}, &.{"(staged)"});
    try settingsValueGate(d, a, project, "invalid-empty");
    try settingsKey(d, "0");
    try d.send("\r");
    try d.quiet(30);
    try settingsScreen(d, a, &.{"Custom: 0_ s"}, &.{"(staged)"});
    try settingsValueGate(d, a, project, "invalid-zero");
    try settingsKey(d, "\x15"); // Ctrl-U must clear all digits, not edit the composer.
    try settingsScreen(d, a, &.{"Custom: _ s"}, &.{});
    try settingsKey(d, "4294967.296"); // Same u32-ms overflow, expressed in seconds.
    try d.send("\r");
    try d.quiet(30);
    try settingsScreen(d, a, &.{"Custom: 4294967.296_ s"}, &.{"(staged)"});
    try settingsValueGate(d, a, project, "invalid-overflow");
    try settingsKey(d, "\x1b[D"); // edit -> candidate list, not parent Settings.
    try settingsScreen(d, a, &.{"> Custom (s)..."}, &.{"Custom:"});
    try settingsValueGate(d, a, project, "edit-cancel");
    try settingsKey(d, "\r");
    try settingsScreen(d, a, &.{"Custom: _ s"}, &.{});
    try settingsKey(d, "120.001");
    // Two Enters in ONE input batch must only stage. The owner drops remaining
    // batch input, publishes a fresh generation, and waits for its frame ACK.
    try settingsKey(d, "\r\r");
    try settingsScreen(d, a, &.{"> 120.001 s (staged)"}, &.{"Custom:"});
    try settingsValueGate(d, a, project, "staged-cancel");
    try settingsKey(d, "\x1b"); // staged candidate -> parent, no save.
    try settingsScreen(d, a, &.{"> Command timeout"}, &.{"Custom ("});
    try settingsValueGate(d, a, project, "canceled");

    try settingsValueOpen(d, a, "Command timeout");
    try settingsScreen(d, a, &.{"> 123.456 s (current)"}, &.{"120.001 s"});
    try settingsValueOpen(d, a, "Custom (s)...");
    try settingsKey(d, "120");
    try settingsKey(d, "\r\r");
    try settingsScreen(d, a, &.{"> 120 s (staged)"}, &.{"Custom:"});
    try settingsValueGate(d, a, project, "command-staged");
    try settingsKey(d, "\r"); // Separate Enter only after fresh ACK and disk gate.
    try settingsScreen(d, a, &.{ "> Command timeout", "120 s" }, &.{"Custom ("});
    try settingsValueGate(d, a, project, "command");

    try settingsValueOpen(d, a, "Request timeout");
    try settingsScreen(d, a, &.{"> 10 s (current)"}, &.{});
    try settingsValueChoose(d, a, "60 s", "Request timeout");
    try settingsValueGate(d, a, project, "request");
    // The retired task timeout is not a setting; no save occurs at this gate.
    try settingsScreen(d, a, &.{"> Request timeout"}, &.{"Task timeout"});
    try settingsValueGate(d, a, project, "task");

    try settingsKey(d, "\x1b[D"); // Settings -> root commands.
    try settingsScreen(d, a, &.{"> /settings"}, &.{"Auto compaction"});
    start = d.used;
    try d.send("\x1b");
    try d.waitIdle(start);
    try settingsScreen(d, a, &.{"fixture-main"}, &.{});
    // Back-to-commands deliberately restores "/". Esc dismisses that menu
    // without discarding the user's input; clear it before a normal prompt.
    try settingsKey(d, "\x15");
    try settingsValueGate(d, a, project, "closed");
    start = d.used;
    try d.send("values-task-private-marker\r");
    try d.waitFrame(start, "values-tool-result-verified");
    try d.waitIdle(start);
    try check(std.mem.indexOf(u8, d.output[start..d.used], "Allow once") == null);
    try settingsScreen(d, a, &.{"fixture-main"}, &.{});
}
