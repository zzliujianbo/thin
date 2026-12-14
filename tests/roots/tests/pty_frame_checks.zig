//! Independent screen and frame scanner checks.
const pty_driver = @import("pty_driver.zig");
const Driver = pty_driver.Driver;
const FrameScanner = pty_driver.FrameScanner;
const Mode = pty_driver.Mode;
const check = pty_driver.check;
const checkPrompt = pty_driver.checkPrompt;
const composerKind = pty_driver.composerKind;
const frame_ack = pty_driver.frame_ack;
const frame_begin = pty_driver.frame_begin;
const frame_end = pty_driver.frame_end;
const idleLine = pty_driver.idleLine;
const progressTail = pty_driver.progressTail;
const promptParts = pty_driver.promptParts;
const reducedMode = pty_driver.reducedMode;
const regular = pty_driver.regular;
const reset_bold = pty_driver.reset_bold;
const settingsColorFrame = pty_driver.settingsColorFrame;
const spinner_theme = pty_driver.spinner_theme;
const std = pty_driver.std;
const pty_settings = @import("pty_settings.zig");
const settingsColor = pty_settings.settingsColor;

/// Deterministic test-only capture fixtures; no PTY, child or product clock.
fn selfAppend(d: *Driver, bytes: []const u8) !void {
    try check(d.used + bytes.len <= d.output.len);
    @memcpy(d.output[d.used..][0..bytes.len], bytes);
    d.used += bytes.len;
}

fn selfCapture(d: *Driver, parts: []const []const u8) !void {
    d.used = 0;
    d.effort_witness = null;
    for (parts) |part| try selfAppend(d, part);
}

fn selfEffortReady(d: *Driver, start: usize, allow_normal: bool) !bool {
    var scanner: ?FrameScanner = null;
    defer if (scanner) |*s| s.deinit();
    return try d.effortIdleReady(start, "fixture-model", "low", allow_normal, &scanner);
}

pub fn frameSelfCheck() !void {
    const d = try std.heap.page_allocator.create(Driver);
    defer std.heap.page_allocator.destroy(d);
    d.* = .{ .master = -1, .slave = -1, .pid = -1, .project = "/fixture/project", .io = undefined, .owned = false, .original = undefined, .flags = 0, .screens = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    defer d.screens.deinit();
    const prefix = frame_begin ++ "\r\x1b[2K";
    const suffix = frame_end ++ frame_ack;
    const status = prefix ++ "\x1b[1A\x1b[2K";
    const next = "\r\n\x1b[2K";
    const plain = "fixture-model@project> ";
    const label = "fixture-model" ++ reset_bold ++ "@";
    const tone = "\x1b[38;2;208;195;180m"; // 200‰, independent of folder width.
    const block = tone ++ "project";
    const ending = reset_bold ++ spinner_theme.prompt_marker ++ ">" ++ spinner_theme.reset ++ " " ++ suffix;
    const low_start = spinner_theme.strong ++ spinner_theme.success ++ label;
    const normal = status ++ next ++ low_start ++ block ++ ending;
    const flash = status ++ spinner_theme.success ++ "Thinking: low" ++ spinner_theme.reset ++ next;
    const low = flash ++ low_start ++ block ++ ending;
    const wrong_color = flash ++ spinner_theme.strong ++ "\x1b[38;5;110m" ++ label ++ block ++ ending;
    const wrong_status = status ++ spinner_theme.muted ++ "Thinking: low" ++ spinner_theme.reset ++ next ++ low_start ++ block ++ ending;
    const high = status ++ "Thinking: high" ++ next ++ plain ++ suffix;
    // Identical visible cells are not enough. Reject a split run (even the
    // same SGR twice), legacy backgrounds, incorrect RGB or inverse video, and
    // style leakage onto the @, marker, or editor separator.
    for ([_][]const u8{
        low_start ++ "p" ++ tone ++ "roject" ++ ending,
        low_start ++ tone ++ "projec" ++ spinner_theme.reset ++ "t" ++ ending,
        low_start ++ tone ++ "p" ++ tone ++ "roject" ++ ending,
        low_start ++ "\x1b[38;5;16;48;5;208mp" ++ tone ++ "r\x1b[38;5;252;48;5;236moject" ++ ending,
        low_start ++ "\x1b[38;5;252;48;5;236mproject" ++ ending,
        low_start ++ "\x1b[38;5;16;48;2;131;83;29mproject" ++ ending,
        low_start ++ "\x1b[38;2;208;196;180mproject" ++ ending,
        low_start ++ "\x1b[38;2;208;195;180;7mproject" ++ ending,
        low_start ++ tone ++ "\x1b[2Jproject" ++ ending,
        low_start ++ "\x1b[38;5;231m\x1b[48;2;131;83;29mproject" ++ ending,
        // 251‰ has a distinguishable tone outside this fixture's low range.
        low_start ++ "\x1b[38;2;210;191;172mproject" ++ ending,
        low_start ++ block ++ ">" ++ spinner_theme.reset ++ " " ++ suffix,
        low_start ++ block ++ reset_bold ++ spinner_theme.accent ++ ">" ++ spinner_theme.reset ++ " " ++ suffix,
        low_start ++ block ++ reset_bold ++ "> " ++ suffix,
        spinner_theme.strong ++ spinner_theme.success ++ "fixture-model" ++ reset_bold ++ tone ++ "@project" ++ ending,
        spinner_theme.strong ++ "(—) " ++ spinner_theme.success ++ label ++ block ++ ending,
    }) |wrong_style| try check(!(try settingsColorFrame(wrong_style, "low", d.project, .low)));
    try check(try settingsColorFrame(low, "low", d.project, .low));
    try check(try settingsColorFrame(normal, "low", d.project, .known_low));
    try check(try settingsColorFrame(low_start ++ "\x1b[38;2;209;192;173mproject" ++ ending, "low", d.project, .low)); // 249‰
    try check(try settingsColorFrame(low_start ++ "\x1b[38;2;204;208;210mproject" ++ ending, "low", d.project, .known_low)); // known zero
    const unknown_block = low_start ++ "\x1b[39mproject" ++ ending;
    try check(try settingsColorFrame(unknown_block, "low", d.project, .low));
    try check(!(try settingsColorFrame(unknown_block, "low", d.project, .known_low)));
    // Two adjacent tones, the midpoint, second ramp and cap.
    for ([_][]const u8{
        "\x1b[38;2;211;188;166mproject",
        "\x1b[38;2;211;188;165mproject",
        "\x1b[38;2;215;175;135mproject",
        "\x1b[38;2;215;155;135mproject",
        "\x1b[38;2;215;135;135mproject",
    }) |valid| {
        try check((try progressTail(valid, "project", .any)).?.len == 0);
        try check((try progressTail(valid, "project", .low)) == null);
    }
    for ([_][]const u8{
        "\x1b[38;5;16;48;2;171;100;19mproject",
        "\x1b[38;5;231;48;2;172;100;19mproject",
        "\x1b[38;2;215;135;136mproject",
    }) |invalid| try check((try progressTail(invalid, "project", .any)) == null);
    // Spaces belonging to the name, unlike padding, share its single SGR.
    const named = low_start ++ tone ++ " project " ++ ending;
    try check(try settingsColorFrame(named, "low", "/fixture/ project ", .low));
    try check(!(try settingsColorFrame(named, "low", d.project, .low)));

    // Settings startup: two ACKs may arrive in one read, without any further
    // redraw. The configured frame may inherit a released bootstrap hint row,
    // but not an unexplained blank row or a hint never delivered in a frame.
    const seed = regular.prior ++ "\r\n";
    const with_mode = frame_begin ++ "\r\n" ++ Driver.startup_mode ++ "\r\n\r\n";
    const bootstrap = with_mode ++ Driver.bootstrap_hint ++ "\r\n> ";
    const configured = status ++ next ++ plain ++ suffix;
    try selfCapture(d, &.{ seed, bootstrap ++ suffix, configured });
    try d.checkStartupFootprint((try d.acknowledgedScreen(0)).?);
    for ([_][]const u8{ with_mode ++ "\r\n> " ++ suffix, bootstrap }) |no_witness| {
        try selfCapture(d, &.{ seed, no_witness, configured });
        d.checkStartupFootprint((try d.acknowledgedScreen(0)).?) catch |err| {
            if (err != error.AcceptanceFailed) return err;
            continue;
        };
        return error.UnwitnessedStartupGap;
    }

    // A correct prompt cannot excuse a missing, wrong-owner or repeated mode
    // row. In particular a duplicate must not masquerade as the optional hint.
    for ([_][]const u8{
        frame_begin ++ "\r\n\r\n\r\n" ++ plain ++ suffix,
        frame_begin ++ "\r\nMode: daemon\r\n\r\n" ++ plain ++ suffix,
        with_mode ++ Driver.startup_mode ++ "\r\n" ++ plain ++ suffix,
    }) |bad_mode| {
        try selfCapture(d, &.{ seed, bad_mode });
        d.checkStartupFootprint((try d.acknowledgedScreen(0)).?) catch |err| {
            if (err != error.AcceptanceFailed) return err;
            continue;
        };
        return error.InvalidStartupModeAccepted;
    }

    // Every nonempty split of sync-begin invalidates the old ACK; only the
    // next complete fresh frame may restore it.
    for (1..frame_begin.len + 1) |n| {
        try selfCapture(d, &.{ normal, low[0..n] });
        try check((try d.acknowledgedScreen(0)) == null);
        try selfAppend(d, low[n..]);
        const view = (try d.acknowledgedScreen(normal.len)) orelse return error.SelfCheckMissingAck;
        try check(composerKind(view, d.project, "fixture-model", "low") == .effort);
    }

    // Exact prompt suffix + cursor, not trimEnd: typed spaces, a multi-character
    // draft and a cursor moved before the draft must never count as empty.
    for ([_][]const u8{
        prefix ++ plain ++ " " ++ suffix,
        prefix ++ plain ++ "  " ++ suffix,
        prefix ++ plain ++ "draft" ++ suffix,
        prefix ++ plain ++ "draft\r\x1b[23C" ++ suffix,
        prefix ++ plain ++ "\r\x1b[22C" ++ suffix,
        prefix ++ "fixture-model ?%@low project> " ++ suffix,
        prefix ++ "fixture-model@other> " ++ suffix,
        prefix ++ "fixture-model@project⠋ " ++ suffix,
        prefix ++ "fixture-model@project! " ++ suffix,
        prefix ++ "(—)" ++ plain ++ suffix,
        prefix ++ "(—) " ++ plain ++ suffix,
        prefix ++ "($7) " ++ plain ++ suffix,
        prefix ++ " " ++ plain ++ suffix,
        prefix ++ "fixture-model@@project> " ++ suffix,
        prefix ++ "fixture-model@project " ++ suffix,
        prefix ++ "fixture-model@ project > " ++ suffix,
        prefix ++ "fixture-model  project > " ++ suffix,
    }) |bad| {
        try selfCapture(d, &.{bad});
        const view = (try d.acknowledgedScreen(0)) orelse return error.SelfCheckMissingAck;
        try check(composerKind(view, d.project, "fixture-model", "low") == .none);
    }
    try selfCapture(d, &.{low});
    const view = (try d.acknowledgedScreen(0)) orelse return error.SelfCheckMissingAck;
    view.wrap = true;
    try check(composerKind(view, d.project, "fixture-model", "low") == .none);

    // Same model, progress block and caret as normal; only the retired footer
    // differs. This frame must fail the ordinary prompt contract.
    try selfCapture(d, &.{status ++ "Context: 3.1%" ++ next ++ low_start ++ block ++ ending});
    const legacy = (try d.acknowledgedScreen(0)) orelse return error.SelfCheckMissingAck;
    if (checkPrompt(d, legacy, "fixture-model", .idle, "")) |_| return error.AcceptedLegacyFooter else |err| {
        if (err != error.AcceptanceFailed) return err;
    }

    var buffer: [256]u8 = undefined;
    // The mode is read at the exact end of the block, not inside editor text.
    // Use the screen's one-cell braille surrogate, not UTF-8 offsets.
    for ([_][]const u8{ "> ", "⠋ ", "! " }, [_]Mode{ .idle, .busy, .local }) |tail, mode| {
        const draft = "  ~ !> trailing  ";
        try selfCapture(d, &.{ prefix ++ "fixture-model@project", tail, draft, suffix });
        const current = (try d.acknowledgedScreen(0)).?;
        try checkPrompt(d, current, "fixture-model", mode, draft);
    }
    const named_prompt = "model@ project > draft";
    const named_parts = promptParts(named_prompt, "/fixture/ project ", 80) orelse return error.MissingPrompt;
    try check(std.mem.eql(u8, named_parts.folder, " project ") and std.mem.eql(u8, named_prompt[named_parts.editor..], "draft"));
    try check(idleLine("> draft", d.project, 7) and !idleLine(".@.> draft", d.project, 7));
    try check(idleLine(".@.> draft", d.project, 8) and idleLine("...@..> draft", d.project, 12));
    for ([_][]const u8{ "($7)> draft", "(~)> draft", "9.0%> draft", "($7)! draft", "($7)~ draft" }) |bad|
        try check(reducedMode(bad) == null and !idleLine(bad, d.project, 7));
    for ([_][]const u8{ "! draft", "~ draft" }, [_]Mode{ .local, .busy }) |line, mode| {
        try check(reducedMode(line) == mode and !idleLine(line, d.project, 7));
    }
    // At 40 columns every mode gets eleven project cells and the same editor origin.
    const wide_folder = "/fixture/abcdefghijklmnop";
    for ([_][]const u8{ ">", "~", "!" }, [_]Mode{ .idle, .busy, .local }) |mark, mode| {
        const cells = try std.fmt.bufPrint(&buffer, "abc@abcdefgh...{s} ! draft", .{mark});
        const p = promptParts(cells, wide_folder, 40) orelse return error.MissingPrompt;
        try check(p.mode == mode and std.mem.eql(u8, cells[p.editor..], "! draft"));
    }
    try check(promptParts("abc@abcdefg...> draft", wide_folder, 40) == null);
    // A flash in the transcript, rather than the status row, is not a witness.
    try selfCapture(d, &.{prefix ++ "Thinking: low" ++ next ++ "other status" ++ next ++ plain ++ suffix});
    try check(composerKind((try d.acknowledgedScreen(0)).?, d.project, "fixture-model", "low") == .normal);

    // One drain can deliver both the actual flash and its expiry. Historical
    // ACKs, a wrong effort, and a partial frame cannot stand in for the flash.
    try selfCapture(d, &.{ normal, low, normal });
    try check(try selfEffortReady(d, normal.len, false));
    const expired = (try d.acknowledgedScreen(normal.len + low.len)) orelse return error.SelfCheckMissingAck;
    try check(composerKind(expired, d.project, "fixture-model", "low") == .normal);
    try checkPrompt(d, expired, "fixture-model", .idle, "");
    try settingsColor(d, normal.len, "low");
    try selfCapture(d, &.{ normal, normal });
    try check(!(try selfEffortReady(d, normal.len, false)));
    try check(try selfEffortReady(d, normal.len, true)); // post-reply only
    try selfCapture(d, &.{ low, normal });
    try check(!(try selfEffortReady(d, low.len, false)));
    try selfCapture(d, &.{ low, frame_begin ++ suffix }); // Fresh ACK, unchanged old effort.
    try check(!(try selfEffortReady(d, low.len, false)));
    try selfCapture(d, &.{ normal, high, normal });
    try check(!(try selfEffortReady(d, normal.len, false)));
    try selfCapture(d, &.{ normal, low[0 .. low.len - suffix.len] });
    try check(!(try selfEffortReady(d, normal.len, false)));
    try selfCapture(d, &.{ normal, status ++ "Thinking: low" ++ next ++ "other-model@project> " ++ suffix, normal });
    try check(!(try selfEffortReady(d, normal.len, false)));
    // A scanner reused across drains advances rather than replaying prefixes.
    try selfCapture(d, &.{ normal, normal });
    var incremental: ?FrameScanner = null;
    defer if (incremental) |*s| s.deinit();
    try check(!(try d.effortIdleReady(normal.len, "fixture-model", "low", false, &incremental)));
    try selfAppend(d, low ++ normal);
    try check(try d.effortIdleReady(normal.len, "fixture-model", "low", false, &incremental));
    for ([_][]const u8{ wrong_color, wrong_status }) |bad| {
        try selfCapture(d, &.{ normal, bad, normal });
        try check(try selfEffortReady(d, normal.len, false));
        settingsColor(d, normal.len, "low") catch |err| {
            if (err != error.SettingsColorMismatch) return err;
            continue;
        };
        return error.UnverifiedEffortColor;
    }
}
