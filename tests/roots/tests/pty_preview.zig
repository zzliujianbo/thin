//! Tool preview phases and cancellation.
const pty_driver = @import("pty_driver.zig");
const Driver = pty_driver.Driver;
const access = pty_driver.access;
const c = pty_driver.c;
const check = pty_driver.check;
const checkPrompt = pty_driver.checkPrompt;
const frame_ack = pty_driver.frame_ack;
const now = pty_driver.now;
const regular = pty_driver.regular;
const spinner_theme = pty_driver.spinner_theme;
const std = pty_driver.std;

/// 验收入口：从环境变量读取二进制、项目目录、HOME 与测试 URL，创建 PTY 并 fork 启动应用，再按 THIN_APP_TEST_MODE 驱动对应的交互场景。
// Tool-preview fixture handshakes are emitted only after replaying a complete
// cursor-ACK frame. Node keeps the SSE response open until each owned gate.

fn previewAbsent(path: [*:0]const u8) !void {
    try check(access(path, 0) == -1 and c._errno().* == @backingInt(c.E.NOENT));
}

// Require the action on the current screen, with no duplicate in scrollback.
fn actionRow(view: *const regular.Screen, needle: []const u8, number: usize) !usize {
    return actionRowAt(view, needle, number, false);
}

fn actionRowAt(view: *const regular.Screen, needle: []const u8, number: usize, indented: bool) !usize {
    var buf: [24]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&buf, "{s}#{d:0>2} ~ ", .{ if (indented) "~ " else "", number });
    try check(view.count(needle) == 1);
    for (view.grid, 0..) |line, row| {
        if (std.mem.indexOf(u8, &line, needle) == null) continue;
        try check(std.mem.startsWith(u8, &line, prefix));
        return row;
    }
    return error.MissingAction;
}

fn previewFrame(d: *Driver, start: usize, needle: []const u8, number: usize, summary: ?[]const u8) !void {
    const until = now() + 10000;
    while (now() < until) {
        try d.drain(20);
        const raw = d.output[0..d.used];
        const view = (try d.acknowledgedScreen(start)) orelse continue;
        const complete = raw[0 .. std.mem.lastIndexOf(u8, raw, frame_ack).? + frame_ack.len];
        if (!view.visible(needle)) continue;
        const line = &view.grid[try actionRow(view, needle, number)];
        {
            // These captures began at startup and *no* call has been released.
            // The waiting marker stays in its slot as its color changes.
            try check(pty_driver.durationSuffix(line) == null);
            if (summary) |value| {
                // Allow path and numeric summary to arrive on separate ticks,
                // but require both on the SAME acknowledged action.
                if (std.mem.indexOf(u8, line, value) == null) continue;
            }
            if (std.mem.eql(u8, needle, "write_file")) {
                try check(std.mem.startsWith(u8, line, "#01 ~ write_file "));
                // The server holds the arguments until this gate. Verify
                // motion across acknowledged frames without another delta.
                var colors: usize = 0;
                inline for (0..8) |step| {
                    const tone = comptime spinner_theme.neutralPulse(step * spinner_theme.panel_interval_ms, 0);
                    if (std.mem.find(u8, complete[start..], tone ++ "·" ++ spinner_theme.tool_name) != null) colors += 1;
                }
                if (colors < 2) continue;
            }
        }
        for ([_][]const u8{ "receiving arguments", "Preparing write", "PREVIEW_RAW_CONTENT_SECRET" }) |hidden|
            try check(std.mem.indexOf(u8, complete, hidden) == null);
        return;
    }
    return error.ToolPreviewFrameTimeout;
}

fn previewPhases(d: *Driver) !void {
    const a_paths = [_][]const u8{ "ash-probe.txt", "birch-probe.txt", "cedar-probe.txt", "elm-probe.txt", "fir-probe.txt" };
    try d.waitIdle(0);
    const start = d.used;
    try d.send("preview-task\r");
    try d.waitVisibleFrame(start, "body-amber is still");
    const partial = (try d.acknowledgedScreen(start)).?;
    try check(!partial.visible("arriving."));
    try Driver.checkSpacing(partial, "preview-task", "body-amber", 1);
    std.debug.print("PREVIEW_GATE=partial-prose\n", .{});
    try d.waitVisibleFrame(d.used, "body-amber is still arriving.");
    const split_start = d.used;
    std.debug.print("PREVIEW_GATE=body-amber\n", .{});
    try d.waitVisibleFrame(split_start, "Tool");
    const split = (try d.acknowledgedScreen(split_start)).?;
    try check(split.count("body-amber") == 1 and !split.visible("write_") and !split.visible("#01"));
    try check(split.visible("Tool~"));
    try check(std.mem.indexOf(u8, d.output[split_start..d.used], spinner_theme.tool_name) != null);
    const slot = for (split.grid[0..split.rows], 0..) |line, row| {
        if (std.mem.startsWith(u8, &line, "Tool")) break row;
    } else return error.MissingToolPlaceholder;
    std.debug.print("PREVIEW_GATE=split-tool\n", .{});
    var full_window_top: ?usize = null;
    var full_window_cursor: ?usize = null;
    for (a_paths, 0..) |path, i| {
        if (i == 3) {
            const before = d.used;
            try d.waitVisibleFrame(before, "before-four");
            const thought = (try d.acknowledgedScreen(before)).?;
            try check(thought.row == full_window_cursor.?);
            for (a_paths[0..3], 0..) |visible, n| {
                try check(try actionRowAt(thought, visible, n + 1, true) == full_window_top.? + n);
            }
            try check(std.mem.indexOf(u8, &thought.grid[full_window_top.? + 3], "before-four") != null);
            std.debug.print("PREVIEW_GATE=before-four\n", .{});
        }
        const since = d.used;
        try d.waitVisibleFrame(since, path);
        // Every new action enters at the bottom, moving surviving rows up
        // without renumbering them or leaking evicted rows into scrollback.
        const active = (try d.acknowledgedScreen(since)).?;
        if (i == 2) full_window_cursor = active.row;
        if (i >= 3) {
            try check(active.row == full_window_cursor.? and !active.visible("before-four"));
            try check(active.count("Earlier") == 0 and active.count("body-amber") == 1);
        }
        if (i == 0) try check((try actionRow(active, path, 1)) == slot and !active.visible("Tool"));
        const first = (i + 1) -| 3;
        for (a_paths[0..first]) |old| try check(active.count(old) == 0);
        var previous: ?usize = null;
        for (a_paths[first .. i + 1], first + 1..) |visible, number| {
            const row = try actionRowAt(active, visible, number, i != 0);
            if (previous) |prev| {
                try check(row == prev + 1);
            } else if (i >= 2) {
                if (full_window_top) |top| try check(row == top) else full_window_top = row;
            }
            previous = row;
        }
        std.debug.print("PREVIEW_GATE={s}\n", .{path});
    }
    const thinking_start = d.used;
    try d.waitVisibleFrame(thinking_start, "post-tool-thinking");
    try check(std.mem.indexOf(u8, d.output[thinking_start..d.used], spinner_theme.thinking ++ "post-tool-thinking") != null);
    const thinking = (try d.acknowledgedScreen(thinking_start)).?;
    try check(thinking.row == full_window_cursor.?);
    _ = try actionRowAt(thinking, a_paths[2], 3, true);
    _ = try actionRowAt(thinking, a_paths[3], 4, true);
    const last_tool = try actionRowAt(thinking, a_paths[4], 5, true);
    try check(last_tool + 1 < thinking.rows);
    try check(std.mem.indexOf(u8, &thinking.grid[last_tool + 1], "post-tool-thinking") != null);
    const transition = d.used;
    std.debug.print("PREVIEW_GATE=post-tool-thinking\n", .{});
    try d.waitVisibleFrame(transition, "body-violet");
    try check(std.mem.indexOf(u8, d.output[transition..d.used], spinner_theme.live_text ++ "body-violet") != null);
    const frozen = (try d.acknowledgedScreen(transition)).?;
    try check(frozen.count("post-tool-thinking") == 0);
    try check(frozen.count("body-amber") == 1 and frozen.count("body-violet") == 1);
    for (a_paths, 0..) |path, i| try check(frozen.count(path) == @as(usize, @intFromBool(i >= 2)));
    std.debug.print("PREVIEW_GATE=body-violet\n", .{});
    const b_paths = [_][]const u8{ "lime-probe.txt", "oak-probe.txt" };
    for (b_paths, 6..) |path, number| {
        const since = d.used;
        try d.waitVisibleFrame(since, path);
        const next = (try d.acknowledgedScreen(since)).?;
        const row = try actionRowAt(next, path, number, true);
        try check(next.count("Earlier") == 0 and next.count("body-amber") == 1 and next.count("body-violet") == 1);
        for (a_paths, 1..) |old, n| try check(next.count(old) == @as(usize, @intFromBool(number - n < 3)));
        try check(row >= 4 and std.mem.indexOf(u8, &next.grid[row - 3], "body-violet") != null);
        try check(std.mem.indexOf(u8, &next.grid[row - 4], "body-amber") != null);
        std.debug.print("PREVIEW_GATE={s}\n", .{path});
    }
    const finish = d.used;
    try d.waitVisibleFrame(finish, "phase-final-answer");
    try d.waitIdle(finish);
    const final = (try d.acknowledgedScreen(finish)).?;
    try check(final.count("Earlier") == 0);
    try check(final.count("body-amber") == 1 and final.count("body-violet") == 1 and final.count("phase-final-answer") == 1);
    for (a_paths) |path| try check(final.count(path) == 0);
    for (b_paths) |path| try check(final.count(path) == 0);
    try Driver.checkSpacing(final, "preview-task", "body-amber", 1);
    try Driver.checkSpacing(final, "body-amber", "body-violet", 0);
    try Driver.checkSpacing(final, "body-violet", "phase-final-answer", 1);
    const reset = d.used;
    try d.send("reset-task\r");
    try d.waitVisibleFrame(reset, "reset-probe.txt");
    _ = try actionRow((try d.acknowledgedScreen(reset)).?, "reset-probe.txt", 1);
    std.debug.print("PREVIEW_GATE=reset-probe.txt\n", .{});
    try d.waitVisibleFrame(reset, "reset-final-answer");
    try d.waitIdle(reset);
    try check((try d.acknowledgedScreen(reset)).?.count("reset-probe.txt") == 0);
    std.debug.print("PREVIEW_GATE=verified\n", .{});
}

// The model has received #01's actual result and is holding #02 open with
// valid arguments. No approval, draft or queued message owns Escape here.
fn previewCancelAfterDone(d: *Driver) !void {
    try d.waitIdle(0);
    const start = d.used;
    try d.send("preview-task\r");
    const done = "write_file esc-done.txt";
    const pending = "bash touch esc-never-started";
    try d.waitVisibleFrame(start, "#02 ~ " ++ pending);
    const before = (try d.acknowledgedScreen(start)).?;
    const first = try actionRow(before, done, 1);
    try check((try actionRow(before, pending, 2)) > first);
    try checkPrompt(d, before, "fixture-model", .busy, "");
    try check(std.mem.startsWith(u8, &before.grid[first], "#01 ~ " ++ done));

    const esc = d.used;
    try d.send("\x1b");
    try d.waitText(esc, "Task canceled");
    try d.waitIdle(esc);
    const final = (try d.acknowledgedScreen(esc)).?;
    try check(final.count(done) == 0);
    const stopped = try actionRow(final, "bash touch esc-never-started", 2);
    try check(std.mem.startsWith(u8, &final.grid[stopped], "#02 ~ bash touch esc-never-started"));
    try check(std.mem.indexOf(u8, d.output[esc..d.used], spinner_theme.muted ++ "–" ++ spinner_theme.tool_name ++ " bash ") != null);
    try Driver.checkSpacing(final, "#02 ~ bash touch esc-never-started", "Task canceled", 1);
    std.debug.print("PREVIEW_GATE=verified\n", .{});
}

pub fn toolPreview(d: *Driver, init: std.process.Init, mode: []const u8, project: []const u8) !void {
    if (std.mem.eql(u8, mode, "tool-preview-phases")) return previewPhases(d);
    if (std.mem.eql(u8, mode, "tool-preview-cancel-after-done")) return previewCancelAfterDone(d);
    const a = init.arena.allocator();
    const target = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ project, "preview-owned.txt" }), 0);
    const canceled = std.mem.eql(u8, mode, "tool-preview-cancel");
    try d.waitIdle(0);
    const start = d.used;
    try d.send("preview-task\r");
    try previewFrame(d, start, "write_file", 1, "+? -? preview");
    try previewAbsent(target);
    std.debug.print("PREVIEW_GATE=header\n", .{});
    // The server withholds the rest of the filename and its closing quote.
    try previewFrame(d, d.used, "preview-owned", 1, "+? -? preview");
    try check(!(try d.acknowledgedScreen(start)).?.visible("preview-owned.txt"));
    try previewAbsent(target);
    std.debug.print("PREVIEW_GATE=partial\n", .{});
    const path_start = d.used;
    try previewFrame(d, path_start, "preview-owned.txt", 1, "+1 -0 preview");
    try previewAbsent(target);
    std.debug.print("PREVIEW_GATE=path-absent\n", .{});
    // Content is already arriving but the call remains unfinished at this gate.
    try d.quiet(250);
    try previewFrame(d, path_start, "preview-owned.txt", 1, "+1 -0 preview");
    try previewAbsent(target);
    if (canceled) {
        const cancel_start = d.used;
        try d.send("\x1b");
        try d.waitText(cancel_start, "Task canceled");
        try d.waitIdle(cancel_start);
        const final = (try d.acknowledgedScreen(cancel_start)).?;
        const stopped = try actionRow(final, "preview-owned.txt", 1);
        try check(std.mem.startsWith(u8, &final.grid[stopped], "#01 ~ write_file preview-owned.txt"));
        try check(std.mem.indexOf(u8, d.output[cancel_start..d.used], spinner_theme.muted ++ "–" ++ spinner_theme.tool_name ++ " write_file ") != null);
        try previewAbsent(target);
        std.debug.print("PREVIEW_GATE=canceled\n", .{});
    } else {
        std.debug.print("PREVIEW_GATE=finish\n", .{});
        try previewFrame(d, d.used, "bash sleep 0.", 2, null);
        try check(!(try d.acknowledgedScreen(start)).?.visible("sleep 0.7"));
        try previewAbsent(target);
        const running = d.used;
        std.debug.print("PREVIEW_GATE=partial-command\n", .{});
        try d.waitRunningFrame(running, "sleep 0.7");
        const running_view = (try d.acknowledgedScreen(running)) orelse return error.MissingRunningFrame;
        const line = &running_view.grid[try actionRow(running_view, "bash sleep 0.7", 2)];
        // The in-progress sleep lasts <1s normally. The measured suffix must
        // be on THIS row, not the already completed write's row.
        const suffix = pty_driver.durationSuffix(line) orelse return error.MissingDuration;
        var buf: [80]u8 = undefined;
        const timer = try std.fmt.bufPrint(&buf, spinner_theme.duration ++ "  {s}" ++ spinner_theme.reset, .{suffix});
        try check(std.mem.indexOf(u8, d.output[running..d.used], timer) != null);
        try d.waitFrame(start, "preview-final-answer");
        try d.waitIdle(start);
        try check(access(target, 0) == 0);
        const final = (try d.acknowledgedScreen(start)).?;
        try check(final.count("preview-owned.txt") == 0 and final.count("sleep 0.7") == 0);
        try check(final.count("preview-final-answer") == 1);
    }
    for ([_][]const u8{ "receiving arguments", "Preparing write", "PREVIEW_RAW_CONTENT_SECRET", "preview-bash-proof" }) |hidden|
        try check(std.mem.indexOf(u8, d.output[start..d.used], hidden) == null);
    std.debug.print("PREVIEW_GATE=verified\n", .{});
}
