test "model only default color prompt has no headers cache or status and preserves cursor" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    _ = try ui.editor.insert("hello\t你");
    try ui.appendDraft(.reasoning, "unprefixed-thought");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Thinking") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "thin |") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "tools trusted") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, ".thin/sessions") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.progress_unknown) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ " hello    你") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "90.0%") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.accent ++ "fixture") == null);
    const decoration = "fixture@?:--%> ";
    const position = try std.fmt.allocPrint(std.testing.allocator, "\r\x1b[{d}C" ++ terminal_module.sync_end ++ "\x1b[?25h", .{text.width(decoration) + text.width("hello    你")});
    defer std.testing.allocator.free(position);
    try std.testing.expect(std.mem.endsWith(u8, ui.frame, position));
    try std.testing.expectEqualStrings("hello\t你", ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
}
test "cursor tracks compact context width without changing the wrapped draft" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    const suffix: [72]u8 = @splat('x');
    const draft = "中文" ++ suffix;
    _ = try ui.editor.insert(draft);
    ui.editor.cursor = "中".len;
    const fields = [_][]const u8{ ":--%", ":9%", ":10%", ":99%", ":100%", ":12%" };
    for ([_]?u64{ null, 9, 10, 99, 100, 12 }, fields) |tokens, field| {
        if (tokens) |n| {
            ui.dirty = false;
            try ui.applyEvent(.{ .context_snapshot = .{ .tokens = n, .limit = 100 } }, false, true);
            try std.testing.expect(ui.dirty);
        }
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@as(usize, 2), ui.tail_composer_rows);
        try std.testing.expectEqual(screen.rows - 2, screen.row);
        try std.testing.expectEqual(text.width("fixture@?") + field.len + text.width("> 中"), screen.col);
        try std.testing.expectEqualStrings(field, screen.grid[screen.row]["fixture@?".len..][0..field.len]);
        try std.testing.expectEqualStrings(draft, ui.editor.bytes.items);
    }
}
test "single composer hides statistics and completion and uses flow and exact braille spinner" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.mode = .calling_model;
    ui.display.meter.reset();
    ui.display.meter.beginCall();
    ui.display.meter.observe(100, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    ui.clock_ms = 600;
    try ui.appendDraft(.assistant, "visible-body");
    _ = try ui.editor.insert("typed-default-color");
    try ui.draw();
    for ([_][]const u8{ "TPS:", "TTFT:", "tokens in:", "summary in:", "cost:", "loading", "Completed", "calling_model" }) |removed| try std.testing.expect(std.mem.find(u8, ui.frame, removed) == null);
    const pulse = theme.command_pulse[(ui.clock_ms / 80) % theme.command_pulse.len];
    const icon = activity.spinner(ui.clock_ms);
    const marker = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}{s} typed-default-color", .{ pulse, icon, theme.reset });
    defer std.testing.allocator.free(marker);
    try std.testing.expect(std.mem.find(u8, ui.frame, marker) != null);
    const palette = theme.modelPalette(ui.display.view(ui.clock_ms).rate_band);
    try std.testing.expect(std.mem.find(u8, ui.frame, palette[@intCast(ui.fast_step % palette.len)]) != null);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("visible-body"));
    // The status is between the body and composer without any blank padding.
    const warning = "Use /login to sign in to the selected provider.";
    try std.testing.expectEqualStrings(warning, std.mem.trimEnd(u8, &screen.grid[screen.rows - 2], " "));
    var warning_count: usize = 0;
    for (screen.grid[0..screen.rows]) |row| warning_count += std.mem.count(u8, &row, warning);
    try std.testing.expectEqual(@as(usize, 1), warning_count);
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.rows - 3], " "));
    try std.testing.expectEqualStrings("visible-body", std.mem.trimEnd(u8, &screen.grid[screen.rows - 4], " "));
    try std.testing.expect(std.mem.find(u8, &screen.grid[screen.rows - 1], "fixture@?:--% ~ typed-default-color") != null);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 680;
    try ui.draw();
    const pulse_next = theme.command_pulse[(ui.clock_ms / 80) % theme.command_pulse.len];
    const icon_next = activity.spinner(ui.clock_ms);
    const marker_next = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}{s} typed-default-color", .{ pulse_next, icon_next, theme.reset });
    defer std.testing.allocator.free(marker_next);
    try std.testing.expect(std.mem.find(u8, ui.frame, marker_next) != null);
    testAcknowledgeFullFrame(&ui);
    ui.mode = null;
    ui.draft = null;
    ui.setNotice(.quiet, "Completed"); // Even old application success notices cannot add a row.
    ui.last_terminal = .{ .status = .success, .usage = .{ .normal_calls = 1, .normal = .{ .input_tokens = 10562, .output_tokens = 873, .cached_input_tokens = 9600 } } };
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], "fixture@?:--%> typed-default-color"));
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ " typed-default-color") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Completed") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "tokens in:") == null);
    testAcknowledgeFullFrame(&ui);
}
test "flow model prefix wraps long editor suffix without changing raw cursor bytes" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const raw: [200]u8 = @splat('x');
    _ = try ui.editor.insert(&raw);
    ui.editor.cursor = 1;
    ui.mode = .calling_model;
    ui.clock_ms = 80;
    var first_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer first_arena.deinit();
    const first_composer = try ui.prepareComposer(first_arena.allocator(), ui.connection.current(), ui.size.columns -| 1);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    // The cursor is on the first wrapped composer row, not the frame's last row.
    try std.testing.expectEqual(screen.rows - 1 - ui.frame_cursor_rows_up, screen.row);
    const first_row = screen.row - first_composer.layout.cursor_row;
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[first_row], "fixture@?:--% ~ x"));
    const first_absolute_row = first_composer.layout.first_row + first_composer.layout.cursor_row;
    try std.testing.expectEqual((if (first_absolute_row == 0) text.width(first_composer.decoration.plain) else 0) + first_composer.layout.cursor_column, screen.col);
    // With no body above it, the composer is preceded only by the fixture's real
    // notice: no reserved blank row and no second composer.
    if (first_row > 0) {
        try std.testing.expect(std.mem.find(u8, &screen.grid[first_row - 1], "Use /login") != null);
        try std.testing.expect(std.mem.find(u8, &screen.grid[first_row - 1], "fixture@?") == null);
    }
    try std.testing.expectEqualStrings(&raw, ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
    ui.editor.cursor = raw.len;
    var last_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer last_arena.deinit();
    const last_composer = try ui.prepareComposer(last_arena.allocator(), ui.connection.current(), ui.size.columns -| 1);
    try ui.draw();
    try screen.replay(ui.frame);
    // The composer is the frame's last block: its final row is the frame row.
    try std.testing.expectEqual(screen.rows - 1 - (last_composer.layout.lines.len - 1 - last_composer.layout.cursor_row), screen.row);
    const last_absolute_row = last_composer.layout.first_row + last_composer.layout.cursor_row;
    try std.testing.expectEqual((if (last_absolute_row == 0) text.width(last_composer.decoration.plain) else 0) + last_composer.layout.cursor_column, screen.col);
    try std.testing.expectEqualStrings(&raw, ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
}
test "resize abandons unknown rows and old completed approval cannot authorize" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.permission = .{ .id = 42, .description = try std.testing.allocator.dupe(u8, "safe preview"), .clipped = false };
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 42), ui.displayed_permission);
    try ui.draw();
    try std.testing.expect(ui.displayed_permission == null);
    ui.frame_offset = 1; // Even a partially written reclaim escape is unsafe after reflow.
    ui.resize(.{ .columns = 70, .rows = 20 });
    try std.testing.expect(ui.frame.len == 0 and ui.frame_offset == 0);
    try std.testing.expectEqualStrings("\x18\x1b[0m" ++ terminal_module.sync_end ++ "\x1b[?25h", ui.resize_rescue);
    ui.resize(.{ .columns = 80, .rows = 24 });
    ui.finishFrame();
    try std.testing.expect(ui.displayed_permission == null);
    // ABA down to the repeated size report cannot schedule an autonomous frame.
    ui.clock_ms += 5000;
    ui.resize(.{ .columns = 80, .rows = 24 });
    ui.animate();
    try std.testing.expect(!ui.drawReady() and ui.frame.len == 0);
    ui.requestDraw(); // Genuine update, not a timer or a geometry repair.
    try ui.draw();
    try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r\x1b[24B"));
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[999B") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[6A") == null);
    // The compact confirmation occupies preview, unconfigured hint and question.
    try std.testing.expectEqual(@as(usize, 3), ui.frame_height);
    try std.testing.expect(ui.displayed_permission == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 42), ui.displayed_permission);
}
test "idle exit drains final transcript and restores shell below the displayed composer on owned PTY" {
    const abi = @import("../platform/terminal_abi.zig");
    var master: c_int = undefined;
    var slave: c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), abi.openpty(&master, &slave, null, null, null));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);
    const master_flags = std.c.fcntl(master, std.c.F.GETFL);
    try std.testing.expect(master_flags >= 0);
    try std.testing.expect(std.c.fcntl(master, std.c.F.SETFL, master_flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) >= 0);
    _ = std.c.write(slave, "prior-shell-output\r\n", 20);
    var terminal = try terminal_module.Terminal.fromFd(slave, false);
    defer terminal.deinit();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.terminal = &terminal;
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    ui.natural_flow = true;
    try ui.draw();
    // Deliver only the opening ESC. It must neither publish an ACK nor be
    // abandoned when new transcript content and Ctrl+D arrive together.
    ui.frame_offset = try terminal.write(ui.frame[0..1]);
    try std.testing.expectEqual(@as(usize, 1), ui.frame_offset);
    ui.finishFrame();
    try std.testing.expect(ui.frame_offset < ui.frame.len and ui.tail_snapshot == null);
    _ = try ui.add(.assistant, "final-exit-reply");
    ui.setNotice(.warning, "pty-footer");
    ui.observeAdvisories();
    try testExitEmptyComposer(&ui);
    try ui.drainExit();
    try std.testing.expect(ui.frame.len == 0 and !ui.dirty);
    try std.testing.expect(ui.records.items[0].output);
    var buffer: [16384]u8 = undefined;
    var used = try captureExitBytes(master, &buffer);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(buffer[0..used]);
    const before_restore = used;
    try std.testing.expectEqual(@as(u8, 0), try finishExit(&terminal, 0, ui.exitQuota(), interrupt.signal));
    used += try captureExitBytes(master, buffer[used..]);
    try expectShellAfterComposer(&screen, buffer[before_restore..used], "pty-shell-next");
    for ([_][]const u8{ "prior-shell-output", "final-exit-reply", "pty-footer", "pty-shell-next" }) |marker|
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
    const output = buffer[0..used];
    try std.testing.expect(std.mem.find(u8, output, "prior-shell-output") != null);
    try std.testing.expect(std.mem.find(u8, output, "final-exit-reply") != null);
    try @import("../tests/regular_screen.zig").rejectFullscreen(output);
    for ([_][]const u8{ "1049", "1047", "\x1b[H", "\x1b[2J" }) |forbidden|
        try std.testing.expect(std.mem.find(u8, output, forbidden) == null);
}
test "application log failure remains visible without poisoning runtime" {
    const ConnectionFixture = struct {
        runtime: r.Runtime = undefined, // 仅借用地址供 ready 状态判断，本测试不调用它。
        failed: bool,

        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{
                .runtime = &self.runtime,
                .model = "fixture",
                .base_url = "http://unused.invalid",
                .log_error = if (self.failed) error.NoSpaceLeft else null,
            };
        }
    };
    for ([_]bool{ false, true }) |failed| {
        var cancel = p.Cancellation{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var connection = ConnectionFixture{ .failed = failed };
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.connection.context = &connection;
        ui.connection.current_fn = ConnectionFixture.current;
        ui.observeAdvisories();
        try ui.draw();
        if (failed) try std.testing.expect(std.mem.find(u8, ui.frame, "Record session journal (.thin/sessions): NoSpaceLeft") != null) else try std.testing.expect(std.mem.find(u8, ui.frame, "Record session journal") == null);
        try std.testing.expect(!ui.poisoned);
        try std.testing.expect(!cancel.isRequested());
    }
}
test "completed producer drains final events before bridge can reset" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();

    ui.prompt = try std.testing.allocator.dupe(u8, "fixture");
    ui.job = .{ .runtime = undefined, .cancel = &cancel, .prompt = ui.prompt.? };
    ui.busy = true;

    const Producer = struct {
        fn run(state: *Ui) void {
            const host = state.bridge.host();
            host.emit_fn(host.context, .{ .text = "old draft" }, state.cancel) catch unreachable;
            host.emit_fn(host.context, .{ .assistant_committed = &.{.{ .text = "canonical final" }} }, state.cancel) catch unreachable;
            state.job.terminal = .{ .status = .success };
            state.job.done.store(true, .release);
        }
    };

    ui.future = try Io.concurrent(std.testing.io, Producer.run, .{&ui});
    try ui.complete();

    // 收尾后草稿已清空，且最终内容不被标记为中断。
    try std.testing.expect(!ui.busy and ui.draft == null);
    try std.testing.expectEqualStrings("canonical final", ui.records.items[0].body.items);
    try std.testing.expect(!ui.records.items[0].interrupted);

    // 收尾后 bridge 必须可以安全复用。
    try bridge.reset();
}
test "local task ownership is announced once and released only after the join" {
    const Tracker = struct {
        begins: usize = 0,
        joins: usize = 0,
        fail_begin: bool = false,
        fn current(_: *anyopaque) Connection.State {
            return .{ .runtime = null, .model = "fixture", .base_url = "" };
        }
        fn begin(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail_begin) return error.OwnerBusy;
            self.begins += 1;
        }
        fn joined(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.joins += 1;
        }
    };
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var tracker: Tracker = .{};
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection.context = &tracker;
    ui.connection.current_fn = Tracker.current;
    ui.connection.task_begin_fn = Tracker.begin;
    ui.connection.task_joined_fn = Tracker.joined;

    // A failed begin publishes nothing and owes no release. The refused start
    // leaves the caller's input exactly as it was.
    try std.testing.expect(try ui.editor.insert("kept draft"));
    tracker.fail_begin = true;
    try std.testing.expectError(error.OwnerBusy, ui.beginTaskOwnership());
    try std.testing.expect(!ui.task_owned);
    try std.testing.expectEqual(@as(usize, 0), tracker.begins);
    try std.testing.expectEqual(@as(usize, 0), tracker.joins);
    try std.testing.expectEqualStrings("kept draft", ui.editor.bytes.items);

    tracker.fail_begin = false;
    try ui.beginTaskOwnership();
    try std.testing.expectEqual(@as(usize, 1), tracker.begins);
    try std.testing.expect(ui.task_owned);
    // A repeated begin never announces a second task.
    try ui.beginTaskOwnership();
    try std.testing.expectEqual(@as(usize, 1), tracker.begins);
    try std.testing.expectEqual(@as(usize, 0), tracker.joins);

    // The release happens only inside complete(), after the future is awaited.
    ui.prompt = try std.testing.allocator.dupe(u8, "fixture");
    ui.job = .{ .runtime = undefined, .cancel = &cancel, .prompt = ui.prompt.? };
    ui.busy = true;
    const Producer = struct {
        fn run(state: *Ui) void {
            state.job.terminal = .{ .status = .success };
            state.job.done.store(true, .release);
        }
    };
    ui.future = try Io.concurrent(std.testing.io, Producer.run, .{&ui});
    try std.testing.expectEqual(@as(usize, 0), tracker.joins);
    try std.testing.expect(ui.task_owned);
    try ui.complete();
    try std.testing.expectEqual(@as(usize, 1), tracker.joins);
    try std.testing.expect(!ui.task_owned);
    try std.testing.expect(!ui.busy);
    // A later completion of the same task cannot release ownership twice.
    try ui.complete();
    try std.testing.expectEqual(@as(usize, 1), tracker.joins);
    try std.testing.expectEqual(@as(usize, 1), tracker.begins);
}
test "remote sessions never announce a local task ownership" {
    const Tracker = struct {
        var begins: usize = 0;
        var joins: usize = 0;
        fn begin(_: *anyopaque) anyerror!void {
            begins += 1;
        }
        fn joined(_: *anyopaque) void {
            joins += 1;
        }
    };
    Tracker.begins = 0;
    Tracker.joins = 0;
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.task_begin_fn = Tracker.begin;
    ui.connection.task_joined_fn = Tracker.joined;
    try std.testing.expect(ui.remote() != null);
    // The backend owns the task, so this view announces and releases nothing:
    // no second task may be started for an attached session.
    try ui.beginTaskOwnership();
    try std.testing.expect(!ui.task_owned);
    try std.testing.expectEqual(@as(usize, 0), Tracker.begins);
    ui.endTaskOwnership();
    try std.testing.expectEqual(@as(usize, 0), Tracker.joins);
}
test "upstream truncated permission preview is deny-only" {
    try text.initLocale();
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();

    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = "incomplete preview" } }, &cancel);
    var item = bridge.pop().?;
    item.display_truncated = true;
    try ui.event(item);
    item.deinit();

    try ui.draw();
    try std.testing.expect(ui.permission.?.clipped);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Deny only") != null);
    ui.displayed_permission = 1;
    ui.displayed_permission_choice = .deny;
    try Ui.key(&ui, .left); // Clipped previews cannot select Allow once.
    try std.testing.expectEqual(ApprovalChoice.deny, ui.permission.?.choice);
    try Ui.key(&ui, .{ .text = .{ .value = "y", .pasted = false } });
    try std.testing.expect(bridge.answer == null);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(?r.Decision, .deny), bridge.answer);
}
test "permissions require a matching displayed frame and never accept paste" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 2, .tool_name = "bash", .description = "fixed fixture" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try Ui.key(&ui, .enter);
    try std.testing.expect(bridge.answer == null);
    ui.displayed_permission = 1;
    ui.displayed_permission_choice = .deny;
    try Ui.key(&ui, .enter);
    try std.testing.expect(bridge.answer == null);

    ui.displayed_permission = 2;
    ui.displayed_permission_choice = .deny;
    try Ui.key(&ui, .{ .text = .{ .value = "y", .pasted = true } });
    try std.testing.expect(bridge.answer == null);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    ui.displayed_permission = 2;
    ui.displayed_permission_choice = .deny;
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(?r.Decision, .deny), bridge.answer);
}
