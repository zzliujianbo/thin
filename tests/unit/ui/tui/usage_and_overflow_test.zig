test "usage command rejects visible arguments and opens the read-only snapshot on a separate Enter after paste" {
    const Owner = struct {
        fn current(_: *anyopaque) Connection.State {
            return .{ .runtime = null, .model = "fixture", .base_url = "", .usage_totals = .{ .total = 31, .input = 21, .output = 10, .incomplete = true }, .quota = .{ .provider = .openai_codex, .status = .ready, .updated_unix = 1234, .primary = .{ .used_percent = 75, .duration_seconds = 18000, .reset_unix = 54321 } } };
        }
    };
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.current_fn = Owner.current;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/usage example", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "/usage example") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.submit();
    try std.testing.expectEqualStrings("Usage: /usage", ui.notice.text);
    ui.wipeEditor();
    try ui.feedInput("\x1b[200~/usage\x1b[201~\r");
    try std.testing.expect(ui.jobs == null and ui.editor_pasted);
    try std.testing.expectEqualStrings("/usage", ui.editor.bytes.items);
    try ui.feedInput("\r");
    try std.testing.expect(ui.jobs.?.kind == .usage and ui.editor.bytes.items.len == 0);
    for ([_][]const u8{ "Session tokens", "Total: 31", "Input: 21", "Output: 10", "Token counts are partial.", "Account: OpenAI Codex/ChatGPT", "Primary: 75% used", "Updated: 1970-01-01 00:20:34 UTC", "Terminal: system TTY\nReported columns: unknown\nLayout columns: 80\nEditor/tool columns: 79" }) |expected|
        try std.testing.expect(std.mem.find(u8, ui.jobs.?.document.?, expected) != null);
    try std.testing.expect(std.mem.find(u8, ui.jobs.?.document.?, "Initial SSH columns:") == null);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.jobs == null and !ui.busy and ui.future == null and ui.input_history.entries.items.len == 0);
}

test "command prompt uses the bang marker and accent color" {
    const rendered = try presentation.prompt(std.testing.allocator, "fixture", null, 79, .{ .command = true });
    defer rendered.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fixture@?:--% ! ", rendered.plain);
    try std.testing.expect(std.mem.endsWith(u8, rendered.styled, "@?" ++ theme.progress_unknown ++ ":--% " ++ theme.reset ++ "\x1b[1m" ++ theme.prompt_marker ++ "!" ++ theme.reset ++ " "));
    const known = try presentation.prompt(std.testing.allocator, "fixture", null, 79, .{ .command = true, .project_dir = "/private/thin/" });
    defer known.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fixture@thin:--% ! ", known.plain);
    try std.testing.expect(std.mem.endsWith(u8, known.styled, "@thin" ++ theme.progress_unknown ++ ":--% " ++ theme.reset ++ "\x1b[1m" ++ theme.prompt_marker ++ "!" ++ theme.reset ++ " "));
}

test "slash candidate emphasis tints only the command token" {
    const a = std.testing.allocator;
    try text.initLocale();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const line = "> /model [exact-id|--refresh]  Select model";
    try putCandidateLine(&out.writer, a, 0, line, 80, theme.selection, false, 2 + "/model [exact-id|--refresh]".len);
    try std.testing.expect(std.mem.find(u8, out.written(), theme.selection ++ "> /model [exact-id|--refresh]" ++ theme.muted ++ "  Select model" ++ theme.reset) != null);
    try std.testing.expect(std.mem.find(u8, out.written(), theme.selection ++ "  Select model") == null);
}

fn footerJobsCurrent(ctx: *anyopaque) Connection.State {
    const fake: *FakeRemote = @ptrCast(@alignCast(ctx));
    var state = FakeRemote.current(ctx);
    state.background = fake.snapshot.background;
    return state;
}

test "foreground tools pulse in orange, children in gray and background jobs have no marker" {
    for ([_]u64{ 0, theme.dot_period_ms / 2 }) |now| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.connection.current_fn = footerJobsCurrent;
        fake.snapshot.background = .{ .active_count = 1, .latest = .{ .id = .from("job"), .command = .from("sleep"), .started_ms = 120 } };
        fake.snapshot.tasks.rows = &.{
            .{ .id = 7, .name = .from("A•B"), .detail = .from("Reading docs"), .started_ms = 0 },
            .{ .id = 8, .name = .from("Child"), .phase = .stopping },
        };
        ui.busy = true;
        try ui.applyEvent(.{ .tool_started = .{ .id = 1, .name = "bash", .started_ms = 0 } }, false, true);
        ui.clock_ms = now;
        try ui.draw();
        const foreground = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}", .{ theme.runningDot(.dark, now).tone, if (now == 0) "•" else "◦" });
        defer std.testing.allocator.free(foreground);
        try std.testing.expect(std.mem.find(u8, ui.frame, foreground) != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ "  sleep  ") != null);
        const child = try std.mem.concat(ui.allocator, u8, &.{ theme.neutralPulse(now, 7), "  ◦ ", theme.tool_name, "#7 A•B" });
        defer ui.allocator.free(child);
        try std.testing.expect(std.mem.find(u8, ui.frame, child) != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "#8 Child · stopping") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "Running tool") == null);
    }
}

test "an unavailable child loses the live marker and timer until reconnection" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.snapshot.tasks.rows = &.{.{ .id = 7, .name = .from("Child"), .started_ms = 1000 }};
    ui.clock_ms = 6000;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("  ~ #7 Child") and screen.visible("5s") and ui.activity_wait_ms == theme.panel_interval_ms);
    fake.snapshot.available = false;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "#7 Child · offline") != null);
    try std.testing.expect(ui.activity_wait_ms == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms += 3000;
    fake.snapshot.available = true;
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("  ~ #7 Child") and screen.visible("8s") and ui.activity_wait_ms == theme.panel_interval_ms);
}

test "background band and child detail share one main hint row above the editable draft" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.natural_flow = true;
    ui.clock_ms = 13000;
    try ui.feedInput("keep draft\x1b[D");
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .braille_cell = '*' };
    try replayToolFrame(&ui, &screen);
    const original_row = screen.row;
    const original_col = screen.col;
    const original_height = ui.tail_height;
    // No transcript, jobs or child rows: the input needs no dedicated gap.
    try std.testing.expectEqual(@as(usize, 1), original_height);
    const jobs = [_]background_status.Job{
        .{ .id = .from("private-instance-19"), .command = .from("zulu"), .started_ms = 1000 },
        .{ .id = .from("private-instance-2"), .command = .from("alpha"), .started_ms = 10000 },
    };
    fake.snapshot.background = .{ .active_count = jobs.len, .latest = jobs[1], .preview = &jobs };
    fake.snapshot.tasks.rows = &.{.{ .id = 7, .name = .from("Child"), .detail = .from("Reading docs") }};
    for ([_][]const u8{ "", "main operation pending", "" }) |hint_| {
        if (hint_.len != 0) ui.setNotice(.operation_pending, hint_) else ui.setNotice(.quiet, "Ready");
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(original_row + 8 + @as(usize, @intFromBool(hint_.len != 0)), screen.row);
        const expected = [_][]const u8{ "Background ~ 2 active", "  zulu" ++ @as([70]u8, @splat(' ')) ++ "12s", "  alpha" ++ @as([70]u8, @splat(' ')) ++ "3s", "", "Subtasks ~ 1 active", "  ~ #7 Child", "    ~ Reading docs", "", hint_ };
        const shown = expected[0 .. expected.len - @intFromBool(hint_.len == 0)];
        for (shown, screen.grid[screen.row - shown.len .. screen.row]) |want, line| {
            try std.testing.expectEqualStrings(want, std.mem.trimEnd(u8, &line, " "));
        }
        try std.testing.expectEqual(original_col, screen.col);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, &screen.grid[screen.row], " "), "keep draft"));
    }
    fake.snapshot.background = .{};
    fake.snapshot.tasks = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(original_height, ui.tail_height);
    try std.testing.expectEqual(original_row, screen.row);
    try std.testing.expectEqual(original_col, screen.col);
    try std.testing.expect(!screen.visible("Background ~") and !screen.visible("zulu") and !screen.visible("Reading docs"));
    try ui.feedInput("X");
    try std.testing.expectEqualStrings("keep drafXt", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits + fake.enqueues);
}

test "conversation and mounted activity regions are separated by one blank row each" {
    for ([_]u2{ 1, 2, 3 }) |regions| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.connection.current_fn = footerJobsCurrent;
        ui.natural_flow = true;
        if (regions & 1 != 0) fake.snapshot.background = .{ .active_count = 1, .latest = .{ .id = .from("job"), .command = .from("work"), .started_ms = 0 } };
        if (regions & 2 != 0) fake.snapshot.tasks.rows = &.{.{ .id = 4, .name = .from("Child"), .detail = .from("Reading docs") }};
        _ = try ui.add(.user, "conversation");
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try replayToolFrame(&ui, &screen);
        const y = for (screen.grid[0..screen.row], 0..) |row, y| {
            if (std.mem.startsWith(u8, &row, "conversation")) break y;
        } else return error.MissingConversation;
        try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[y + 1], " "));
        try std.testing.expect(std.mem.startsWith(u8, &screen.grid[y + 2], if (regions & 1 != 0) "Background ~ 1 active" else "Subtasks ~ 1 active"));
        if (regions & 1 != 0) {
            try std.testing.expectEqualStrings("Background ~ 1 active", std.mem.trimEnd(u8, &screen.grid[y + 2], " "));
            try std.testing.expect(std.mem.find(u8, &screen.grid[y + 3], "work") != null);
        }
        if (regions == 3) {
            try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[y + 4], " "));
            try std.testing.expect(std.mem.startsWith(u8, &screen.grid[y + 5], "Subtasks ~ 1 active"));
        }
    }
}

test "background viewport displays all eighteen fitting jobs without a jobs overflow row" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.natural_flow = true;
    ui.size.rows = 24;
    ui.clock_ms = 2000;
    var buf: [48]u8 = undefined;
    const jobs = try std.testing.allocator.alloc(background_status.Job, 18);
    defer std.testing.allocator.free(jobs);
    for (jobs, 0..) |*row, i| {
        const name = try std.fmt.bufPrint(&buf, "fitting-job-{d:0>2}", .{i});
        row.* = .{ .id = .from(name), .command = .from(name), .started_ms = 0 };
    }
    fake.snapshot.background = .{ .active_count = jobs.len, .preview = jobs, .latest = jobs[jobs.len - 1] };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = ui.size.rows, .braille_cell = '*' };
    try replayToolFrame(&ui, &screen);
    var shown: usize = 0;
    for (screen.grid[0..screen.row]) |line| {
        const label = std.mem.trimEnd(u8, &line, " ");
        if (!std.mem.startsWith(u8, label, "  fitting-job-")) continue;
        try std.testing.expect(std.mem.startsWith(u8, label, try std.fmt.bufPrint(&buf, "  fitting-job-{d:0>2}  ", .{shown})) and std.mem.endsWith(u8, label, "2s") and label.len == 79);
        shown += 1;
    }
    try std.testing.expectEqual(jobs.len, shown);
    try std.testing.expect(!screen.visible("/jobs"));
    try std.testing.expectEqual(@as(usize, 0), fake.manages);
}

test "background overflow yields just enough rows for the newest complete foreground failure" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.size.rows = 12;
    const jobs: [20]background_status.Job = @splat(.{ .id = .from("owned"), .command = .from("job"), .started_ms = 0 });
    fake.snapshot.background = .{ .active_count = jobs.len, .latest = jobs[jobs.len - 1], .preview = &jobs };
    _ = try ui.add(.user, "prior conversation");
    try ui.toolCompleted(1, .{ .kind = .read, .label = "older-target" }, .{ .text = "FileNotFound", .is_error = true }, false);
    try ui.toolCompleted(2, .{ .kind = .read, .label = "newest-target" }, .{ .text = "AccessDenied", .is_error = true }, false);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = ui.size.rows };
    try replayToolFrame(&ui, &screen);
    const row = for (screen.grid[0..screen.row], 0..) |line, i| {
        if (std.mem.find(u8, &line, "newest-target") != null) break i;
    } else return error.MissingForegroundFailure;
    try std.testing.expect(row + 1 < screen.row and std.mem.find(u8, &screen.grid[row + 1], "AccessDenied") != null);
    try std.testing.expect(!screen.visible("older-target") and !screen.visible("FileNotFound"));
    const heading = for (screen.grid[row + 2 .. screen.row], row + 2..) |line, i| {
        if (std.mem.trimEnd(u8, &line, " ").len != 0) break i;
    } else return error.MissingBackgroundHeader;
    try std.testing.expectEqualStrings("Background ~ 20 active", std.mem.trimEnd(u8, &screen.grid[heading], " "));
    try std.testing.expect(screen.visible("/jobs"));
}

test "background overflow counts unseen jobs and PgUp PgDn still page only children" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.size.rows = 13;
    ui.clock_ms = 2000;
    var buf: [64]u8 = undefined;
    var jobs: [12]background_status.Job = undefined;
    for (&jobs, 0..) |*job, i| job.* = .{
        .id = .from(try std.fmt.bufPrint(&buf, "owned-background-id-{d}", .{i})),
        .command = .from(try std.fmt.bufPrint(&buf, "command-{d:0>2}", .{i})),
        .started_ms = 0,
    };
    fake.snapshot.background = .{ .active_count = jobs.len, .latest = jobs[jobs.len - 1], .preview = &jobs };
    var children: [12]subagent_status.Row = @splat(.{ .name = .from("Child"), .detail = .from("Inspect") });
    for (&children, 1..) |*child, id| child.id = id;
    fake.snapshot.tasks.rows = &children;
    try ui.feedInput("draft");
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = ui.size.rows, .braille_cell = '*' };
    var first_visible: usize = 0;
    for (0..3) |page| {
        if (page != 0) try Ui.key(&ui, if (page == 1) .page_down else .page_up);
        try replayToolFrame(&ui, &screen);
        var shown: usize = 0;
        var header: ?usize = null;
        for (screen.grid[0..screen.row], 0..) |raw, i| {
            const line = std.mem.trimEnd(u8, &raw, " ");
            if (std.mem.eql(u8, line, "Background ~ 12 active")) {
                try std.testing.expect(header == null);
                header = i;
            }
            if (!std.mem.startsWith(u8, line, "  command-")) continue;
            try std.testing.expectEqual((header orelse return error.MissingBackgroundHeader) + 1 + shown, i);
            try std.testing.expect(std.mem.startsWith(u8, line, try std.fmt.bufPrint(&buf, "  command-{d:0>2}  ", .{shown})) and std.mem.endsWith(u8, line, "2s") and line.len == 79);
            shown += 1;
        }
        try std.testing.expect(shown > 0 and shown < jobs.len);
        if (page == 0) first_visible = shown else try std.testing.expectEqual(first_visible, shown);
        const more = header.? + 1 + shown;
        try std.testing.expect(more + 1 < screen.row);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "  +{d} more ~ /jobs", .{jobs.len - shown}), std.mem.trimEnd(u8, &screen.grid[more], " "));
        try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[more + 1], " "));
        try std.testing.expect(std.mem.startsWith(u8, &screen.grid[more + 2], "  ~ #"));
        try std.testing.expect(screen.visible("#1 Child") == (page != 1));
        try std.testing.expect(screen.visible("PgUp/PgDn") and !screen.visible("owned-background-id"));
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.manages + fake.submits + fake.enqueues);
}

test "background overflow in one remaining row keeps the total and jobs entry point" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    fake.snapshot.busy = true;
    fake.snapshot.steering = 2;
    fake.snapshot.previews = &.{ .{ .id = 1, .text = "queued one" }, .{ .id = 2, .text = "queued two" } };
    const jobs = [_]background_status.Job{
        .{ .id = .from("owned-1"), .command = .from("alpha"), .started_ms = 0 },
        .{ .id = .from("owned-2"), .command = .from("beta"), .started_ms = 0 },
        .{ .id = .from("owned-3"), .command = .from("gamma"), .started_ms = 0 },
    };
    fake.snapshot.background = .{ .active_count = jobs.len, .latest = jobs[2], .preview = &jobs };
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.current_fn = footerJobsCurrent;
    ui.size.rows = 7;
    try ui.feedInput("unsent");
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = ui.size.rows };
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.row >= 3);
    try std.testing.expectEqualStrings("3 background jobs ~ /jobs", std.mem.trimEnd(u8, &screen.grid[screen.row - 2], " "));
    try std.testing.expect(ui.activityClockWaitMs() == null);
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.row - 1], " "));
    try std.testing.expect(!screen.visible("alpha") and !screen.visible("beta") and !screen.visible("gamma"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, &screen.grid[screen.row], " "), "unsent"));
}

test "login notice after saving OpenRouter guides model selection until attached" {
    var state: Connection.State = .{
        .runtime = null,
        .base_url = "",
        .model = "",
        .settings_notice = .init(.login_required, "Sign in"),
        .model_providers = &.{.{ .name = "openrouter" }},
    };
    try std.testing.expectEqual(SetupHint.select, setupHint(state).?);
    state.model = "openrouter/openai/gpt-4o-mini";
    try std.testing.expectEqual(SetupHint.login, setupHint(state).?);
    state.available = true;
    try std.testing.expect(setupHint(state) == null);
}

test "clearing an adopted suggestion does not schedule a second identical frame before Tab" {
    const proposal = "repeat this suggestion";
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 7, .status = .ready, .text = .from(proposal) } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.observeAdvisories();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\t");
    try std.testing.expectEqualStrings(proposal, ui.editor.bytes.items);

    // Input arrives between the advisory poll and draw. Give the next turn
    // enough time to stage a redundant frame if observation fell behind.
    ui.observeAdvisories();
    try ui.feedInput("\x15");
    try ui.draw();
    ui.dirty = false;
    ui.urgent_draw = false;
    ui.clock_ms += draw_interval_ms;
    ui.observeAdvisories();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(!ui.drawDue());
    try ui.feedInput("\t");
    try std.testing.expectEqualStrings(proposal, ui.editor.bytes.items);
}

test "next wait distinguishes a staged frame, drawable work and borrowed queue items" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.dirty = false;
    try std.testing.expectEqual(idle_poll_ms, ui.nextWaitMs(false));
    try std.testing.expectEqual(0, ui.nextWaitMs(true));
    ui.dirty = true;
    ui.urgent_draw = false;
    ui.clock_ms = ui.last_draw_ms + draw_interval_ms - 1;
    try std.testing.expectEqual(1, ui.nextWaitMs(false));
    ui.dirty = false;
    const host = ui.bridge.host();
    try host.emit_fn(host.context, .{ .user_committed = .{ .id = 1, .text = "input" } }, ui.cancel);
    try std.testing.expectEqual(0, ui.nextWaitMs(false));
    var item = ui.bridge.pop().?;
    defer item.deinit();
    try std.testing.expect(!ui.bridgeEmpty());
    try std.testing.expectEqual(idle_poll_ms, ui.nextWaitMs(false));
    try host.emit_fn(host.context, .{ .finished = .{ .status = .canceled } }, ui.cancel);
    try std.testing.expectEqual(0, ui.nextWaitMs(false));
    _ = ui.bridge.takeTerminal();
}

test "frame scratch is reusable only after a full ACK and stays bounded" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    ui.allocator = counter.allocator();
    defer harness.deinit(&ui);
    var calls: [3]usize = undefined;
    for (&calls) |*count| {
        const initial = counter.alloc_index;
        try ui.draw();
        ui.frame_offset = ui.frame.len - 1;
        ui.finishFrame();
        try std.testing.expect(ui.frame_spare == null and ui.frame_arena != null);
        testAcknowledgeFullFrame(&ui);
        count.* = counter.alloc_index - initial;
        try std.testing.expect(ui.frame_spare != null and ui.frame_arena == null);
    }
    try std.testing.expect(calls[2] < calls[0]);
    try ui.draw();
    _ = try ui.frame_arena.?.allocator().alloc(u8, Ui.frame_cache_limit + 1);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.frame_spare == null);
    try ui.draw();
    ui.discardResizedFrame();
    try std.testing.expect(ui.frame_spare == null);
    ui.secret_mode = true;
    try ui.draw();
    ui.secret_mode = false;
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.frame_spare == null);
}

test "cheap local text keeps its deadline while SSH and costly frames throttle bursts" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    var terminal = ui.terminal.*;
    ui.terminal = &terminal;
    defer harness.deinit(&ui);
    ui.display_changed = false;
    ui.urgent_draw = false;
    ui.last_draw_ms = 100;
    ui.clock_ms = 108;
    ui.requestBodyDraw();
    try std.testing.expect(ui.drawDue());
    ui.requestBodyDraw();
    try std.testing.expect(ui.drawDue());
    terminal.remote = true;
    try std.testing.expect(!ui.drawDue());
    try std.testing.expectEqual(4, ui.cadenceWaitMs());
    terminal.remote = false;
    ui.last_body_draw = .costly;
    try std.testing.expectEqual(8, ui.cadenceWaitMs());
    ui.urgent_draw = true;
    try std.testing.expect(ui.drawDue());
    ui.urgent_draw = false;
    ui.requestDraw();
    ui.requestBodyDraw();
    ui.requestBodyDraw();
    try std.testing.expect(ui.drawDue());
}

test "text wakes may only share an existing local draw deadline" {
    var harness: UiFixture = .{};
    var fake: FakeRemote = .{};
    var actions: FakeAsync = .{};
    var ui = harness.initAsync(&fake, &actions);
    var terminal = ui.terminal.*;
    ui.terminal = &terminal;
    defer harness.deinit(&ui);
    var gate: std.atomic.Value(bool) = .init(false);
    ui.connection.async_actions.?.body_wait = &gate;
    ui.last_draw_ms = 100;
    ui.clock_ms = 103;
    ui.dirty = false;
    ui.display_changed = false;
    ui.urgent_draw = false;
    var wait: u16 = idle_poll_ms;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    try std.testing.expectEqual(idle_poll_ms, wait);

    ui.requestBodyDraw();
    try std.testing.expect(ui.bodyWait(&wait) == &gate);
    try std.testing.expectEqual(5, wait);
    wait = 1;
    try std.testing.expect(ui.bodyWait(&wait) == &gate);
    try std.testing.expectEqual(1, wait);
    wait = 0;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    wait = 5;
    ui.urgent_draw = true;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    ui.urgent_draw = false;
    terminal.remote = true;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    terminal.remote = false;
    ui.last_body_draw = .costly;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    ui.last_body_draw = .cheap;
    ui.resize_waiting = true;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    ui.resize_waiting = false;

    try ui.appendDraft(.assistant, "live");
    try ui.draw();
    ui.dirty = false;
    try std.testing.expect(ui.bodyWait(&wait) == null);
    testAcknowledgeFullFrame(&ui);
    wait = 16;
    ui.clock_ms = ui.last_draw_ms + 2;
    try std.testing.expect(ui.bodyWait(&wait) == &gate);
    try std.testing.expectEqual(6, wait);
    ui.clock_ms = ui.last_draw_ms + draw_interval_ms;
    try std.testing.expect(ui.bodyWait(&wait) == null);
}

test "activity panels keep their screen rows when a new phase refills the tool window" {
    const t = std.testing;
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const Case = struct {
        height: usize = 24,
        todo: bool = false,
        bg: bool = false,
        child: bool = false,
        queue: bool = false,
        floating: bool = false,
        multiline: bool = false,
        reasoning: bool = true,
        hint: bool = false,
    };
    for ([_]Case{
        .{ .todo = true },
        .{ .bg = true },
        .{ .child = true },
        .{ .bg = true, .todo = true, .hint = true },
        .{ .height = 14, .todo = true },
        .{ .todo = true, .bg = true, .child = true, .queue = true },
        .{ .todo = true, .bg = true, .child = true, .queue = true, .floating = true },
        .{ .todo = true, .bg = true, .child = true, .floating = true, .multiline = true, .reasoning = false },
    }) |case| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.connection.current_fn = footerJobsCurrent;
        ui.size.rows = case.height;
        ui.natural_flow = true;
        ui.show_reasoning = case.reasoning;
        var screen: Screen = .{ .rows = case.height, .braille_cell = '*' };
        if (case.floating) screen.row = 2 else try seedPriorBottom(&screen);
        ui.entry_origin = .{ .size = ui.size, .row = screen.row };
        if (case.bg) fake.snapshot.background = .{ .active_count = 1, .latest = .{ .id = .from("job"), .command = .from("watch"), .started_ms = 0 } };
        if (case.child) fake.snapshot.tasks.rows = &.{.{ .id = 7, .name = .from("Child"), .detail = .from("Reading docs") }};
        if (case.queue) {
            fake.snapshot.steering = 1;
            fake.snapshot.previews = &.{.{ .id = 1, .kind = .steering, .text = "queued" }};
        }
        if (case.todo) {
            const list = try @import("../core/todo.zig").List.from(&.{
                .{ .content = "Read files", .status = .in_progress },
                .{ .content = "Change files", .status = .pending },
                .{ .content = "Run tests", .status = .pending },
            });
            _ = ui.todo_panel.observe(&list, 0, true);
        }
        _ = try ui.add(.user, "inspect");
        _ = try ui.editor.insert(if (case.multiline) "keep draft\nsecond line" else "keep draft");
        try ui.replaceCommitted(&.{ .{ .text = "First phase" }, .{ .tool_call = .{ .id = "first", .name = "bash", .arguments = "{}" } } }, false, true);
        for (0..3) |_| try ui.toolCompleted(null, .{ .kind = .read, .label = "old.txt" }, .{ .text = "" }, false);
        if (case.hint) ui.setNotice(.operation_pending, "sync pending");
        try replayToolFrame(&ui, &screen);
        const cursor = screen.row;
        try t.expectEqual(case.height - 1, cursor);
        const start = try rowStartingWith(&screen, if (case.queue) "S ~ queued" else if (case.bg) "Background" else if (case.child) "Subtasks" else "Todo");
        const previous = screen.grid;
        for (0..7) |step| {
            switch (step) {
                0 => try emitToolUi(&ui, .{ .text = "Next phase" }),
                1 => try emitToolUi(&ui, .{ .assistant_committed = &.{ .{ .text = "Next phase" }, .{ .tool_call = .{ .id = "next", .name = "bash", .arguments = "{}" } } } }),
                2, 3, 4 => try ui.toolCompleted(null, .{ .kind = .read, .label = "new.txt" }, .{ .text = "" }, false),
                5 => try emitToolUi(&ui, .{ .text = "Final answer\nwith another line" }),
                else => try emitToolUi(&ui, .{ .text = "\na\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\np\nq\nr\ns\nt\nu\nv\nw\nlast line" }),
            }
            if (case.hint) ui.setNotice(.operation_pending, "sync pending");
            try replayToolFrame(&ui, &screen);
            try t.expectEqual(cursor, screen.row);
            for (start..cursor) |row| try t.expectEqualStrings(&previous[row], &screen.grid[row]);
            try t.expect(!screen.visible("old.txt") and screen.visible("keep draft"));
            if (step >= 2 and step <= 4) try t.expectEqual(step - 1, screen.count("new.txt"));
            if (step == 6) try t.expect(screen.visible("last line"));
        }
    }
}

test "phase reports and recent calls survive queued messages and task lists" {
    const t = std.testing;
    var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.natural_flow = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .braille_cell = '*' };
    _ = try ui.add(.user, "inspect");
    try ui.appendDraft(.assistant, "Checking files\n\n");
    try replayToolFrame(&ui, &screen);
    try ui.replaceCommitted(&.{
        .{ .text = "Checking files\n\n" },
        .{ .tool_call = .{ .id = "first", .name = "read_file", .arguments = "{}" } },
    }, false, true);
    try ui.toolCompleted(null, .{ .kind = .read, .label = "alpha.txt" }, .{ .text = "" }, false);
    try ui.toolCompleted(null, .{ .kind = .read, .label = "beta.txt" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try ui.replaceCommitted(&.{
        .{ .text = "The files use different formats." },
        .{ .tool_call = .{ .id = "check", .name = "bash", .arguments = "{}" } },
    }, false, true);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "check-results" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("Earlier") and screen.visible("Checking files"));
    fake.snapshot.steering = 1;
    fake.snapshot.follow_up = 1;
    fake.snapshot.previews = &.{
        .{ .id = 1, .kind = .steering, .text = "current" },
        .{ .id = 2, .kind = .follow_up, .text = "next" },
    };
    fake.snapshot.background = .{ .active_count = 1, .latest = .{ .id = .from("job"), .command = .from("watch"), .started_ms = 0 } };
    fake.snapshot.tasks.rows = &.{.{ .id = 5, .name = .from("Child"), .detail = .from("Reading docs") }};
    try ui.feedInput("draft");
    // The result can arrive one frame before the mode changes. The call
    // already owns its row throughout this transition.
    ui.mode = .executing_tool;
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("check-results") and !screen.visible("Running tool"));
    ui.mode = .calling_model;
    for ([_][]const u8{ "Waiting for response", "sync pending", "Waiting for response" }, 0..) |status, i| {
        if (i == 1) ui.setNotice(.operation_pending, status) else ui.setNotice(.quiet, "Ready");
        try replayToolFrame(&ui, &screen);
        try expectAdjacentRows(&screen, "The files use different formats.", "check-results");
        try expectAdjacentRows(&screen, "S ~ current", "F ~ next");
        try expectAdjacentRows(&screen, "Background ~ 1 active", "watch");
        try expectAdjacentRows(&screen, "Subtasks ~ 1 active", "#5 Child");
        try expectAdjacentRows(&screen, "#5 Child", "Reading docs");
        try t.expectEqual(i == 1, screen.visible("sync pending"));
        try t.expect(!screen.visible("Waiting for response"));
        try t.expect(std.mem.find(u8, &screen.grid[screen.row], "draft") != null);
        try t.expect(!screen.visible("Earlier"));
    }
    const expanded = screen.row;
    fake.snapshot.background = .{};
    fake.snapshot.tasks = .{};
    fake.snapshot.previews = &.{};
    fake.snapshot.steering = 0;
    fake.snapshot.follow_up = 0;
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(expanded, screen.row);
    try t.expect(screen.visible("draft") and !screen.visible("Waiting for response"));
    try expectBlankBetween(&screen, "inspect", "Checking files");
    try expectAdjacentRows(&screen, "Checking files", "The files use different formats.");
    try expectAdjacentRows(&screen, "The files use different formats.", "check-results");
    try t.expect(!screen.visible("alpha.txt") and !screen.visible("beta.txt"));
    try t.expectEqual(@as(usize, 1), screen.count("The files use different formats."));
    try t.expectEqualStrings("draft", ui.editor.bytes.items);
    try t.expect(!screen.visible("watch") and !screen.visible("Reading docs") and !screen.visible("F ~ next"));
}

fn expectFooterRows(screen: *const @import("../tests/regular_screen.zig").Screen, expected: []const []const u8) !void {
    try std.testing.expect(screen.row + 1 >= expected.len);
    for (expected, screen.grid[screen.row + 1 - expected.len .. screen.row + 1]) |want, line| {
        const actual = std.mem.trimEnd(u8, &line, " ");
        if (want.len == 0) try std.testing.expectEqualStrings("", actual) else try std.testing.expect(std.mem.find(u8, actual, want) != null);
    }
}

test "waiting status fits the footer and changes when a tool starts" {
    for ([_]usize{ 20, 21 }) |columns| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.size.columns = columns;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = columns };
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqualStrings(if (columns == 20) "Waiting" else "Waiting for response", std.mem.trimEnd(u8, &screen.grid[screen.row - 1], " "));
        try ui.applyEvent(.{ .state = .executing_tool }, false, true);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqualStrings("Running tool", std.mem.trimEnd(u8, &screen.grid[screen.row - 1], " "));
    }
}

test "intermittent thoughts stay above steering and Todo without moving the draft" {
    const t = std.testing;
    for ([_]usize{ 8, 24 }) |height| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.size.rows = height;
        ui.connection.current_fn = footerJobsCurrent;
        ui.natural_flow = true;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = height };
        _ = try ui.add(.user, "target.txt");
        fake.snapshot.steering = 1;
        fake.snapshot.previews = &.{.{ .id = 1, .kind = .steering, .text = "please check" }};
        const list = try @import("../core/todo.zig").List.from(&.{.{ .content = "Run tests", .status = .in_progress }});
        _ = ui.todo_panel.observe(&list, 0, true);
        try ui.feedInput("draft");
        try replayToolFrame(&ui, &screen);
        const cursor = screen.row;
        const slot = try rowStartingWith(&screen, "Waiting for response");
        const queued = try rowStartingWith(&screen, "S ~ please check");
        const todo = try rowStartingWith(&screen, "Todo 0/1");
        try t.expect(slot < queued and queued < todo and todo < cursor);
        for ([_]?[]const u8{ "First thought", null, "Next thought", null }) |thought| {
            if (thought) |line| try ui.appendDraft(.reasoning, line) else ui.discardReasoning();
            try replayToolFrame(&ui, &screen);
            try t.expectEqual(slot, try rowStartingWith(&screen, thought orelse "Waiting for response"));
            try t.expectEqual(queued, try rowStartingWith(&screen, "S ~ please check"));
            try t.expectEqual(todo, try rowStartingWith(&screen, "Todo 0/1"));
            try t.expectEqual(cursor, screen.row);
            try t.expect(screen.visible("target.txt") and screen.visible("draft"));
        }
        fake.snapshot.steering = 0;
        fake.snapshot.previews = &.{};
        try ui.appendDraft(.reasoning, "Todo only");
        try replayToolFrame(&ui, &screen);
        try t.expect(try rowStartingWith(&screen, "Todo only") < try rowStartingWith(&screen, "Todo 0/1"));
        try t.expect(!screen.visible("please check"));
    }
}

test "a short queue preview shares a seven-row screen with the tool window" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.natural_flow = true;
    ui.size.rows = 7;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = ui.size.rows, .braille_cell = '*' };
    try ui.toolCompleted(null, .{ .kind = .read, .label = "visible.txt" }, .{ .text = "" }, false);
    fake.snapshot.steering = 2;
    fake.snapshot.follow_up = 1;
    fake.snapshot.previews = &.{
        .{ .id = 1, .kind = .steering, .text = "oldest" },
        .{ .id = 2, .kind = .steering, .text = "second" },
        .{ .id = 3, .kind = .follow_up, .text = "third" },
    };
    try ui.feedInput("draft");
    try replayToolFrame(&ui, &screen);
    try expectFooterRows(&screen, &.{ "visible.txt", "", "S ~ oldest", "S ~ second", "F ~ third", "", "draft" });
    try std.testing.expect(!screen.visible("Waiting for response"));

    // A queued follow-up must not stop the busy composer between replies.
    ui.dirty = false;
    ui.clock_ms += activity.spinner_interval_ms;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "⠙" ++ theme.reset) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "second") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "third") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try expectFooterRows(&screen, &.{ "visible.txt", "", "S ~ oldest", "S ~ second", "F ~ third", "", "draft" });
}

test "streaming quick answers share one separator with the queue" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.natural_flow = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .braille_cell = '*' };
    _ = try ui.add(.user, "inspect");
    ui.quick = .{};
    try ui.quick.?.record.append(ui.allocator, "question\npartial");
    fake.snapshot.follow_up = 1;
    fake.snapshot.previews = &.{.{ .id = 1, .kind = .follow_up, .text = "later" }};
    try ui.feedInput("draft");
    try replayToolFrame(&ui, &screen);
    try expectFooterRows(&screen, &.{ "inspect", "", "Waiting for response", "/q question", "partial", "", "F ~ later", "", "draft" });
}

test "canceling with or without a timing summary leaves one blank before the status" {
    for ([_]?u64{ null, 456 }) |duration| {
        var fake = FakeRemote{ .snapshot = .{ .available = true } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .braille_cell = '*' };
        ui.queueTerminalNotice(.{ .status = .canceled, .detail = error.Canceled, .duration_ms = duration });
        try ui.feedInput("draft");
        for (0..2) |_| {
            try replayToolFrame(&ui, &screen);
            try expectFooterRows(&screen, &.{ if (duration == null) canceled_notice else "0 tool calls", "", "draft" });
        }
    }
}

test "tool preview separates the report before its final text arrives" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .braille_cell = '*' };
    _ = try ui.add(.user, "inspect");
    try ui.feedInput("draft");
    try ui.applyEvent(.{ .tool_views = .{ .generation = 1, .phase = .begin } }, false, true);
    try ui.applyEvent(.{ .text = "Checking files" }, false, true);
    try replayToolFrame(&ui, &screen);
    try ui.applyEvent(.{ .tool_preview = .{ .index = 0, .arguments = "" } }, false, true);
    try replayToolFrame(&ui, &screen);
    try expectFooterRows(&screen, &.{ "inspect", "", "Checking files", "Tool", "", "draft" });
    try ui.applyEvent(.{ .tool_view = .{ .key = .{ .generation = 1, .index = 0 }, .name = "read_file", .fields = .{ .path = .{ .text = "alpha.txt" } } } }, false, true);
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = "Checking files" },
        .{ .tool_call = .{ .id = "read", .name = "read_file", .arguments = "{}" } },
    } }, false, true);
    try replayToolFrame(&ui, &screen);
    try expectFooterRows(&screen, &.{ "inspect", "", "Checking files", "alpha.txt", "", "draft" });
    try std.testing.expectEqual(@as(usize, 1), screen.count("Checking files"));
}
