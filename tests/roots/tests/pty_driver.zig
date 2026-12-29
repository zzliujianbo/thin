//! Linux/Intel Darwin application PTY acceptance. Never opens the user's terminal.
//! 中文：应用级 PTY 验收驱动，只使用 openpty 创建的伪终端，不打开用户自己的终端。

pub const std = @import("std");
pub const builtin = @import("builtin");
pub const darwin = builtin.os.tag == .macos;
pub const c = std.c;
pub const abi = @import("../platform/terminal_abi.zig");
pub const posix_terminal = @import("../platform/posix_terminal.zig");
pub const openpty = abi.openpty;
pub const regular = @import("regular_screen.zig");
pub const spinner_theme = @import("../ui/theme.zig");

/// The composer shares a palette entry with the timer. Check the actual
/// suffix on the acknowledged action row, including its two-cell separator.
pub fn durationSuffix(row: []const u8) ?[]const u8 {
    const line = std.mem.trimEnd(u8, row, " ");
    const start = std.mem.lastIndexOf(u8, line, "  ") orelse return null;
    const suffix = line[start + 2 ..];
    if (suffix.len < 2 or !std.ascii.isDigit(suffix[0]) or suffix[suffix.len - 1] != 's') return null;
    for (suffix[1 .. suffix.len - 1]) |byte| {
        if (!std.ascii.isDigit(byte) and byte != '.' and byte != 'm') return null;
    }
    return suffix;
}

// libc 符号声明：fork/exec、信号、进程组与 PTY 控制相关函数。
pub extern "c" fn fork() c_int;
pub extern "c" fn signal(c_int, *const fn (c_int) callconv(.c) void) ?*const fn (c_int) callconv(.c) void;

/// 由信号处理器置位的中断标志；acquire/release 保证驱动循环能及时看到它。
var interrupted: std.atomic.Value(bool) = .init(false);

/// 信号处理器：只写原子标志，保持 async-signal-safe。
pub fn onSignal(_: c_int) callconv(.c) void {
    interrupted.store(true, .release);
}

pub extern "c" fn setsid() c_int;
pub extern "c" fn getsid(c_int) c_int;
pub extern "c" fn tcsetpgrp(c_int, c_int) c_int;
pub extern "c" fn chdir([*:0]const u8) c_int;
pub extern "c" fn dup2(c_int, c_int) c_int;
pub extern "c" fn execve([*:0]const u8, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8) c_int;
pub extern "c" fn _exit(c_int) noreturn;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
/// 创建 0700 且属于本 UID 的独占目录；模板必须以 6 个 X 结尾。
pub extern "c" fn mkdtemp([*:0]u8) ?[*:0]u8;
pub extern "c" fn kill(c_int, c_int) c_int;
pub extern "c" fn getpgid(c_int) c_int;

/// 返回单调时钟的毫秒数；时钟读取失败时返回 0。
pub fn now() i64 {
    var t: c.timespec = undefined;
    // Target libc CLOCK_MONOTONIC: Linux=1, Darwin=6.
    if (c.clock_gettime(.MONOTONIC, &t) != 0) return 0;
    return t.sec * 1000 + @divTrunc(t.nsec, 1000000);
}

/// 断言辅助：条件不成立时返回 AcceptanceFailed。
pub fn check(ok: bool) !void {
    if (!ok) return error.AcceptanceFailed;
}

// Check visible table cells, not padding or the number of physical rows a
// long cell needs. regular.Screen represents each wide CJK glyph as two '~'.
pub fn checkTwoColumnTable(a: std.mem.Allocator, view: *const regular.Screen, header: [2][]const u8, first: []const u8, second: ?[]const u8, logical_rows: usize, rule_width: usize, end_marker: []const u8) !void {
    var cells: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&cells) |*cell| cell.deinit(a);
    var rows: usize = 0;
    var rules: usize = 0;
    var prior_rule = false;
    var pipe_col: usize = 0;
    var last_table_row: ?usize = null;
    for (0..view.history_len + view.rows) |index| {
        const line = if (index < view.history_len) &view.history[index] else &view.grid[index - view.history_len];
        const text = std.mem.trim(u8, line, " ");
        if (std.mem.eql(u8, text, end_marker)) {
            // Both fixture sources separate the final row and marker by one blank.
            try check(index == (last_table_row orelse return error.MissingTableColumn) + 2);
            break;
        }
        const col = std.mem.indexOfScalar(u8, line[0..view.columns], '|') orelse {
            if (last_table_row != null) try check(text.len == 0);
            continue;
        };
        if (last_table_row) |previous| {
            try check(index == previous + 1 and col == pipe_col);
        } else {
            try check(std.mem.startsWith(u8, line, header[0])); // No outer frame or indent.
            pipe_col = col;
        }
        last_table_row = index;
        const rule = std.mem.trim(u8, text, "-|").len == 0;
        if (rule) {
            try check(text.len == rule_width);
            rules += 1;
        }
        try check(!(rule and prior_rule) and (rows != 1 or rule));
        prior_rule = rule;
        var parts = std.mem.splitScalar(u8, text, '|');
        for (&cells, header) |*cell, title| {
            const part = std.mem.trim(u8, parts.next() orelse return error.MissingTableColumn, " ");
            if (rows == 0) {
                try check(std.mem.eql(u8, part, title));
            } else if (rule) {
                try check(part.len != 0 and std.mem.trim(u8, part, "-").len == 0);
            } else {
                for (part) |b| if (b != ' ') try cell.append(a, b);
            }
        }
        try check(parts.next() == null);
        rows += 1;
    }
    try check(!prior_rule and rules == logical_rows and rows > 2 and std.mem.eql(u8, cells[0].items, first));
    if (second) |expected| try check(std.mem.eql(u8, cells[1].items, expected));
}

pub const frame_begin = "\x1b[?2026h";
pub const frame_end = "\x1b[?2026l";
pub const frame_ack = "\x1b[?25h";
const Frame = struct { begin: usize, end: usize, complete: bool };
const ComposerKind = enum { none, effort, normal };

pub const Mode = enum { idle, busy, local };
pub const PromptParts = struct { model: []const u8, folder: []const u8, mode: Mode, editor: usize };

fn decorationBudget(columns: usize) usize {
    const cols = columns -| 1; // Right margin is not passed to presentation.prompt.
    return cols - @min(@as(usize, 24), cols / 3);
}

fn contextLength(tail: []const u8) ?usize {
    if (std.mem.startsWith(u8, tail, ":--%")) return ":--%".len;
    if (tail.len == 0 or tail[0] != ':') return null;
    const end = std.mem.indexOfScalar(u8, tail[0..@min(tail.len, ":100%".len)], '%') orelse return null;
    const digits = tail[1..end];
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    if (digits.len == 3 and !std.mem.eql(u8, digits, "100")) return null;
    return end + 1;
}

/// The logical screen maps each braille spinner to one '~'. Match the clipped
/// basename by extent, not a terminator in the draft (which may begin with '!',
/// '~' or spaces).
pub fn promptParts(row: []const u8, project: []const u8, columns: usize) ?PromptParts {
    const at = std.mem.indexOfScalar(u8, row, '@') orelse return null;
    const model = row[0..at];
    if (model.len == 0 or std.mem.indexOfScalar(u8, model, ' ') != null) return null;
    const folder = std.fs.path.basename(project);
    const budget = decorationBudget(columns) -| 3; // @, one-cell marker and editor space.
    const show_context = budget >= 26;
    const room = if (show_context) budget - ":100% ".len else budget;
    const width = @min(room / 2, folder.len);
    const start = at + 1;
    const end = start + width;
    if (end > row.len) return null;
    var marker = end;
    if (show_context) {
        marker += contextLength(row[end..]) orelse return null;
        if (marker >= row.len) return null;
        if (row[marker] != '>') {
            if (row[marker] != ' ' or marker + 1 >= row.len or row[marker + 1] == '>') return null;
            marker += 1;
        }
    }
    const editor = marker + 2;
    if (width == 0 or model.len > room - width or editor > row.len) return null;
    const dots = if (folder.len > width) @min(width, @as(usize, 3)) else 0;
    if (!std.mem.eql(u8, row[start .. end - dots], folder[0 .. width - dots]) or
        !std.mem.eql(u8, row[end - dots .. end], "..."[0..dots]) or
        row[marker + 1] != ' ') return null;
    const mode: Mode = switch (row[marker]) {
        '>' => .idle,
        '~' => .busy,
        '!' => .local,
        else => return null,
    };
    return .{ .model = model, .folder = row[start..end], .mode = mode, .editor = editor };
}

/// Reduced and unconfigured prefixes have only the typed marker and editor space.
pub fn reducedMode(row: []const u8) ?Mode {
    if (row.len < 2 or row[1] != ' ') return null;
    return switch (row[0]) {
        '>' => .idle,
        '!' => .local,
        '~' => .busy,
        else => null,
    };
}

pub fn idleLine(row: []const u8, project: []const u8, columns: usize) bool {
    if (reducedMode(row)) |mode| return mode == .idle;
    const p = promptParts(row, project, columns) orelse return false;
    return p.mode == .idle;
}

/// Blank grid padding is not editor input. Compare every draft byte, including
/// typed spaces, and reject both extra cells and a misplaced end cursor.
pub fn exactDraft(view: *const regular.Screen, start: usize, draft: []const u8, cursor: usize) bool {
    const row = &view.grid[view.row];
    return !view.wrap and start + draft.len <= view.columns and view.col == start + cursor and
        std.mem.startsWith(u8, row[start..], draft) and std.mem.trimEnd(u8, row[start + draft.len ..], " ").len == 0;
}

pub fn composerKind(view: *const regular.Screen, project: []const u8, model: []const u8, effort: []const u8) ComposerKind {
    if (view.row >= view.rows or view.row >= view.grid.len or view.col >= view.columns or view.wrap) return .none;
    const line = &view.grid[view.row];
    const p = promptParts(line, project, view.columns) orelse return .none;
    if (!std.mem.eql(u8, p.model, model) or p.mode != .idle or !exactDraft(view, p.editor, "", 0)) return .none;
    if (statusField(view, "Thinking: ")) |level| return if (std.mem.eql(u8, level, effort)) .effort else .none;
    return .normal;
}

/// Status belongs to the row immediately above the single-line editor. Never
/// use a matching field in scrollback, the transcript or the current draft.
pub fn statusField(view: *const regular.Screen, name: []const u8) ?[]const u8 {
    if (view.row == 0) return null;
    const line = std.mem.trimEnd(u8, view.grid[view.row - 1][0..view.columns], " ");
    if (!std.mem.startsWith(u8, line, name)) return null;
    return line[name.len..];
}

pub fn checkPrompt(d: *const Driver, view: *const regular.Screen, model: []const u8, mode: Mode, draft: []const u8) !void {
    const p = promptParts(&view.grid[view.row], d.project, view.columns) orelse return error.MissingPrompt;
    try check(statusField(view, "Context:") == null);
    try check(std.mem.eql(u8, p.model, model) and p.mode == mode);
    try check(exactDraft(view, p.editor, draft, draft.len));
}

/// Reconstruct ACK-prefix screens incrementally, only when a caller actually
/// needs historical evidence. Each captured byte is replayed at most once per
/// scan; sparse frames inherit the prior screen rather than inventing pixels.
pub const FrameScanner = struct {
    view: *regular.Screen,
    consumed: usize = 0,
    witness: ?Frame = null,

    pub fn init(columns: usize) !FrameScanner {
        const view = try std.heap.page_allocator.create(regular.Screen);
        view.* = .{ .columns = columns };
        return .{ .view = view };
    }

    pub fn deinit(self: *FrameScanner) void {
        std.heap.page_allocator.destroy(self.view);
    }

    pub fn next(self: *FrameScanner, bytes: []const u8) !?Frame {
        const ack = std.mem.indexOfPos(u8, bytes, self.consumed, frame_ack) orelse return null;
        const begin = std.mem.lastIndexOf(u8, bytes[self.consumed..ack], frame_begin);
        const end = ack + frame_ack.len;
        const complete = begin != null and ack >= frame_end.len and
            std.mem.eql(u8, bytes[ack - frame_end.len .. ack], frame_end);
        const frame: Frame = .{ .begin = self.consumed + (begin orelse 0), .end = end, .complete = complete };
        try self.view.replay(bytes[self.consumed..end]);
        self.consumed = end;
        return frame;
    }

    fn findEffort(self: *FrameScanner, bytes: []const u8, start: usize, project: []const u8, model: []const u8, effort: []const u8) !?Frame {
        if (self.witness) |frame| return frame;
        while (true) {
            const previously_effort = composerKind(self.view, project, model, effort) == .effort;
            const frame = (try self.next(bytes)) orelse return null;
            // An unrelated ACK that merely retains an old effort is not proof
            // of this action. Require an actual transition to the exact slot.
            if (frame.complete and frame.begin >= start and !previously_effort and
                composerKind(self.view, project, model, effort) == .effort)
            {
                self.witness = frame;
                return frame;
            }
        }
    }
};

/// Return the newest complete checkpoint id in the test project, if any.
/// Product output no longer carries a resume command, so PTY fixtures discover
/// the id from the saved checkpoint itself.
fn latestSessionId(io: std.Io, project: []const u8) ?[32]u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sessions_path = std.fmt.bufPrint(&path_buf, "{s}/.thin/sessions", .{project}) catch return null;
    var sessions = std.Io.Dir.openDirAbsolute(io, sessions_path, .{ .iterate = true }) catch return null;
    defer sessions.close(io);
    var iterator = sessions.iterate();
    var best: ?[32]u8 = null;
    var best_ms: i64 = std.math.minInt(i64);
    while (iterator.next(io) catch return null) |entry| {
        if (entry.name.len != 40 or !std.mem.endsWith(u8, entry.name, ".session")) continue;
        const id = entry.name[0..32];
        var valid = true;
        for (id) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) {
            valid = false;
            break;
        };
        if (!valid) continue;
        const stat = sessions.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file) continue;
        const ms: i64 = stat.mtime.toMilliseconds();
        if (best == null or ms > best_ms) {
            best = id[0..32].*;
            best_ms = ms;
        }
    }
    return best;
}

/// PTY 驱动器：持有 master/slave 与子进程 PID，负责读写终端、收集输出，并校验退出状态与终端恢复情况。
pub const Driver = struct {
    /// 主端 fd：驱动方通过它向应用发送按键、读取屏幕输出。
    master: c_int,
    /// 从端 fd：作为子进程的 stdin/stdout/stderr；用于结束时检查 termios 是否恢复。
    slave: c_int,
    /// 子进程 PID。
    pid: c_int,
    /// 测试项目根目录，用于退出后定位检查点会话 ID。
    project: []const u8,
    /// 文件系统 I/O 实例。
    io: std.Io,
    /// 子进程是否仍归本驱动器所有（未被回收）。回收后置为 false，之后不再发信号，避免 PID 被复用后误杀。
    owned: bool = true,
    /// waitpid 返回的原始状态字（正常退出时 exit code 位于高 8 位）。
    status: c_int = 0,
    /// 启动前 slave 的 termios，结束时用于比对是否完整恢复。
    original: abi.Termios,
    /// 启动前 slave 的 fcntl 标志，结束时用于比对。
    flags: c_int,
    /// 输出缓冲区，固定 2 MiB 上限；超出时返回 OutputLimit。
    output: [2 * 1024 * 1024]u8 = undefined,
    /// output 中已写入的字节数。
    used: usize = 0,
    settings_key_start: usize = 0,
    columns: usize = 80,
    /// Owns every explicit screen snapshot returned by `screen()`. One Screen
    /// is ~330 KiB (160x24 grid plus 2048 history rows), far beyond the
    /// acceptance stack, so snapshots live here until Driver.deinit.
    screens: std.heap.ArenaAllocator,
    /// Single heap scratch screen reused by `acknowledgedScreen()`, which is
    /// polled frequently. Owners must not retain the pointer across another
    /// call; use `screen()` for an independent snapshot.
    scratch: ?*regular.Screen = null,
    /// Evidence for the most recent changed-effort wait, including the actual
    /// acknowledged frame even when the current screen has already expired.
    effort_witness: ?Frame = null,
    effort_witness_start: usize = 0,

    /// 在最多 ms 毫秒内轮询 master 并读尽可读数据；若子进程仍归属本驱动器，则非阻塞检查它是否已退出。
    pub fn drain(self: *Driver, ms: c_int) !void {
        if (interrupted.load(.acquire)) return error.DriverInterrupted;
        var poll = [_]c.pollfd{.{ .fd = self.master, .events = 1, .revents = 0 }};
        _ = c.poll(&poll, 1, ms);
        while (true) {
            var buf: [8192]u8 = undefined;
            const n = c.read(self.master, &buf, buf.len);
            if (n <= 0) break;
            const count: usize = @intCast(n);
            if (self.used + count > self.output.len) return error.OutputLimit;
            @memcpy(self.output[self.used..][0..count], buf[0..count]);
            self.used += count;
        }

        if (self.owned) {
            // WNOHANG：非阻塞回收，避免 drain 被子进程挂住。
            const result = waitpid(self.pid, &self.status, c.W.NOHANG);
            if (result == self.pid) {
                self.owned = false;
            } else if (result < 0 and c._errno().* != @backingInt(c.E.INTR)) {
                // ECHILD: never signal a possibly reused PID.
                if (c._errno().* == @backingInt(c.E.CHILD)) self.owned = false;
                return error.WaitFailed;
            }
        }
    }

    /// 等待 output 中自 start 偏移之后出现 needle，最长 10 秒；期间子进程提前退出则失败。
    pub fn waitText(self: *Driver, start: usize, needle: []const u8) !void {
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            if (std.mem.indexOf(u8, self.output[start..self.used], needle) != null) return;
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    /// A visible menu fragment is not an acknowledged complete owned frame.
    pub fn waitFrame(self: *Driver, start: usize, needle: []const u8) !void {
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            const bytes = self.output[start..self.used];
            if (std.mem.indexOf(u8, bytes, needle)) |at| {
                if (std.mem.indexOf(u8, bytes[at + needle.len ..], "\x1b[?25h") != null) return;
            }
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    /// A redraw may be an asynchronous pending frame. Inspect only a complete
    /// acknowledged screen, never historical text or an unfinished latest diff.
    /// Polling reuses one Driver-owned scratch Screen: the result is valid only
    /// until the next acknowledgedScreen() call.
    pub fn acknowledgedScreen(self: *Driver, start: usize) !?*regular.Screen {
        return self.acknowledgedScreenWithBraille(start, '~');
    }

    fn acknowledgedScreenWithBraille(self: *Driver, start: usize, braille_cell: u8) !?*regular.Screen {
        const bytes = self.output[0..self.used];
        const ack = std.mem.lastIndexOf(u8, bytes, "\x1b[?25h") orelse return null;
        if (ack < start) return null;
        const after = bytes[ack + frame_ack.len ..];
        if (std.mem.indexOf(u8, after, frame_begin) != null) return null;
        // read() can stop at *any* byte of the next sync-begin. Even a lone
        // ESC is an unfinished latest frame, not permission to reuse the ACK.
        for (1..frame_begin.len) |n| {
            if (std.mem.endsWith(u8, after, frame_begin[0..n])) return null;
        }
        if (self.scratch == null) self.scratch = try self.screens.allocator().create(regular.Screen);
        const view = self.scratch.?;
        view.* = .{ .columns = self.columns, .braille_cell = braille_cell };
        try view.replay(bytes[0 .. ack + frame_ack.len]);
        return view;
    }

    pub fn waitVisibleFrame(self: *Driver, start: usize, text_: []const u8) !void {
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            if (try self.acknowledgedScreen(start)) |view| if (view.visible(text_)) return;
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    /// Require the configured fixture and exact editor. The launcher's
    /// reduced prompt may appear before the settings reply or Tab completion.
    pub fn waitCompletedDraft(self: *Driver, start: usize, draft: []const u8) !*regular.Screen {
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            if (try self.acknowledgedScreen(start)) |view| {
                if (promptParts(&view.grid[view.row], self.project, view.columns)) |p| {
                    if (p.mode == .idle and std.mem.eql(u8, p.model, "fixture-model") and exactDraft(view, p.editor, draft, draft.len)) {
                        try check(statusField(view, "Context:") == null);
                        return view;
                    }
                }
            }
            if (!self.owned) return error.EarlyExit;
        }
        return error.MenuCompletionDeadline;
    }

    /// A generated/ready caption is visible before execution. Require both a
    /// current complete row and the execution-only measured timer after the gate.
    pub fn waitRunningFrame(self: *Driver, start: usize, command: []const u8) !void {
        const prefix = "~ bash ";
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            if (try self.acknowledgedScreenWithBraille(start, '^')) |view| {
                for (&view.grid) |*row| {
                    const start_col = std.mem.indexOf(u8, row, prefix) orelse continue;
                    const label = std.mem.trimStart(u8, row[start_col + prefix.len ..], " ");
                    if (std.mem.startsWith(u8, label, command) and durationSuffix(row) != null) return;
                }
            }
            if (!self.owned) return error.EarlyExit;
        }
        return error.RunningToolFrameTimeout;
    }

    /// Completion restores `>`. Require the current acknowledged idle editor,
    /// its basename and expiry of any transient effort confirmation.
    pub fn waitIdle(self: *Driver, start: usize) !void {
        try self.waitIdleUntil(start, now() + 10000);
    }

    pub fn waitIdleUntil(self: *Driver, start: usize, until: i64) !void {
        return self.waitIdleWidth(start, until, self.columns);
    }

    pub fn waitIdleWidth(self: *Driver, start: usize, until: i64, columns: usize) !void {
        while (now() < until) {
            try self.drain(20);
            // A pending-submit redraw can contain an idle prefix before the
            // busy/answer frames. Historical raw matches are not current idle.
            if (try self.acknowledgedScreen(start)) |view| {
                const composer = &view.grid[view.row];
                // The default approval choice also begins with the reduced
                // "> " prefix while the decision is awaiting acknowledgement.
                if (std.mem.startsWith(u8, composer, "> Allow once ") and std.mem.find(u8, composer, " Deny ") != null) continue;
                if (idleLine(composer, self.project, columns) and statusField(view, "Thinking: ") == null) return;
            }
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    /// Only post-reply callers may accept an ordinary status without a new
    /// effort witness. Changed-effort waits recover a delivered flash from the
    /// capture when a later expiry ACK arrived in the same drain.
    pub fn waitEffortIdle(self: *Driver, start: usize, model: []const u8, effort: []const u8, allow_normal: bool) !void {
        self.effort_witness = null;
        self.effort_witness_start = start;
        var scanner: ?FrameScanner = null;
        defer if (scanner) |*s| s.deinit();
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            if (try self.effortIdleReady(start, model, effort, allow_normal, &scanner)) return;
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    pub fn effortIdleReady(self: *Driver, start: usize, model: []const u8, effort: []const u8, allow_normal: bool, scanner: *?FrameScanner) !bool {
        const view = (try self.acknowledgedScreen(start)) orelse return false;
        const kind = composerKind(view, self.project, model, effort);
        if (kind == .none) return false;
        if (allow_normal) return true; // Only used after a completed reply.
        if (scanner.* == null) scanner.* = try FrameScanner.init(self.columns);
        const ack = std.mem.lastIndexOf(u8, self.output[0..self.used], frame_ack).?;
        if (scanner.*) |*s| {
            if (try s.findEffort(self.output[0 .. ack + frame_ack.len], start, self.project, model, effort)) |frame| {
                self.effort_witness = frame;
                self.effort_witness_start = start;
                return true;
            }
        }
        return false;
    }

    /// Login promises a settled model composer, not an effort confirmation.
    pub fn waitAuthSettlement(self: *Driver, start: usize, model: []const u8, effort: []const u8) !void {
        const until = now() + 10000;
        while (now() < until) {
            try self.drain(20);
            if (try self.acknowledgedScreen(start)) |view| {
                if (composerKind(view, self.project, model, effort) != .none) return;
            }
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    /// Busy evidence requires a project and percentage, a renderer-owned braille
    /// marker and the subsequent completed-frame cursor acknowledgement.
    pub fn waitBusy(self: *Driver, start: usize) !void {
        const until = now() + 10000;
        var scanner = try FrameScanner.init(self.columns);
        defer scanner.deinit();
        while (now() < until) {
            try self.drain(20);
            while (try scanner.next(self.output[0..self.used])) |frame| {
                if (!frame.complete or frame.begin < start) continue;
                const row = &scanner.view.grid[scanner.view.row];
                const p = promptParts(row, self.project, self.columns) orelse continue;
                if (p.mode != .busy) continue;
                const bytes = self.output[frame.begin..frame.end];
                const after = (try progressEnd(bytes, p.folder, .any)) orelse continue;
                if (!std.mem.startsWith(u8, after, " " ++ reset_bold)) continue;
                const pulse = after[1 + reset_bold.len ..];
                // Accept only the running-tool palette, with a reset before
                // the editor's space. Neither TPS nor effort colors qualify.
                for (spinner_theme.command_pulse) |tone| {
                    if (!std.mem.startsWith(u8, pulse, tone)) continue;
                    const marker = pulse[tone.len..];
                    for ([_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }) |icon| {
                        if (std.mem.startsWith(u8, marker, icon) and
                            std.mem.startsWith(u8, marker[icon.len..], spinner_theme.reset ++ " ") and
                            std.mem.indexOf(u8, marker[icon.len..], frame_ack) != null) return;
                    }
                }
            }
            if (!self.owned) return error.EarlyExit;
        }
        return error.VisibleTextTimeout;
    }

    pub fn checkSpacing(screen_value: *const regular.Screen, before: []const u8, after: []const u8, blank_rows: usize) !void {
        var first: ?usize = null;
        var second: ?usize = null;
        for (0..screen_value.history_len + screen_value.grid.len) |i| {
            const line = if (i < screen_value.history_len) &screen_value.history[i] else &screen_value.grid[i - screen_value.history_len];
            if (first == null and std.mem.indexOf(u8, line, before) != null) first = i;
            if (second == null and std.mem.indexOf(u8, line, after) != null) second = i;
        }
        try check(first != null and second != null);
        try check(second.? == first.? + 1 + blank_rows);
        for (first.? + 1..second.?) |gap| {
            const line = if (gap < screen_value.history_len) &screen_value.history[gap] else &screen_value.grid[gap - screen_value.history_len];
            for (line) |byte| try check(byte == ' ');
        }
    }

    pub const startup_mode = "Mode: foreground";
    pub const bootstrap_hint = "Start with /login, then /model";

    /// Prior output, entry gap, one plain mode record and its separator.
    /// This driver owns an empty runtime directory: it never attaches to a daemon.
    fn checkStartupPrefix(view: *const regular.Screen) !void {
        try check(view.rows > 4 and view.rows <= view.grid.len);
        try check(view.history_len == 0 and view.count(regular.prior) == 1);
        try check(std.mem.eql(u8, std.mem.trimEnd(u8, &view.grid[0], " "), regular.prior));
        try check(view.count("Mode:") == 1);
        try check(std.mem.eql(u8, std.mem.trimEnd(u8, &view.grid[2], " "), startup_mode));
        for ([_]usize{ 1, 3 }) |row| try check(std.mem.trimEnd(u8, &view.grid[row], " ").len == 0);
    }

    fn checkStartupComposer(self: *const Driver, view: *const regular.Screen) !void {
        try check(view.row < view.rows and view.col < view.columns);
        try check(statusField(view, "Context:") == null);
        var composers: usize = 0;
        for (view.grid, 0..) |line, row| {
            if (idleLine(&line, self.project, self.columns)) {
                composers += 1;
                try check(row == view.row);
            }
        }
        try check(composers == 1);
        const start = if (promptParts(&view.grid[view.row], self.project, self.columns)) |p| p.editor else 2;
        try check(exactDraft(view, start, "", 0));
        try checkComposerTail(view);
    }

    pub fn checkStartupFootprint(self: *const Driver, view: *const regular.Screen) !void {
        try checkStartupPrefix(view);
        if (view.visible("Welcome to Thin")) {
            try check(view.count("Welcome") == 1 and view.row == 12);
            try check(std.mem.indexOf(u8, &view.grid[4], "Welcome to Thin") != null);
            try check(std.mem.startsWith(u8, &view.grid[8], "Project  "));
            try check(std.mem.startsWith(u8, &view.grid[9], "Model    "));
            try check(std.mem.trimEnd(u8, &view.grid[10], " ").len == 0);
            try check(std.mem.indexOf(u8, &view.grid[11], "/login") != null or std.mem.indexOf(u8, &view.grid[11], "/model") != null);
            return self.checkStartupComposer(view);
        }
        if (view.visible("Welcome back")) {
            try check(view.count("Welcome back") == 1);
            try check(view.row == 13 or view.row == 14);
            try check(std.mem.startsWith(u8, &view.grid[8], "Project  "));
            try check(std.mem.startsWith(u8, &view.grid[9], "Model    "));
            try check(std.mem.startsWith(u8, &view.grid[11], "/model  Model   /resume  Sessions   /usage  Usage"));
            try check(std.mem.trimEnd(u8, &view.grid[12], " ").len == 0);
            return self.checkStartupComposer(view);
        }
        try check(view.row == 4 or view.row == 5);
        try self.checkStartupComposer(view);
        if (view.row == 5 and std.mem.trimEnd(u8, &view.grid[4], " ").len == 0) {
            // A single drain can include both bootstrap and configured ACKs.
            // Clearing the setup hint preserves its ACKed footprint; an extra
            // blank row on an actual first paint is still a failure.
            try check(promptParts(&view.grid[5], self.project, self.columns) != null);
            var scanner = try FrameScanner.init(self.columns);
            defer scanner.deinit();
            while (try scanner.next(self.output[0..self.used])) |frame| {
                if (!frame.complete) continue;
                const first = scanner.view;
                try checkStartupPrefix(first);
                try check(first.row == 5 and first.col == 2 and
                    std.mem.eql(u8, std.mem.trimEnd(u8, &first.grid[4], " "), bootstrap_hint) and
                    std.mem.eql(u8, std.mem.trimEnd(u8, &first.grid[5], " "), ">"));
                try self.checkStartupComposer(first);
                break;
            } else return error.MissingStartupFrame;
        }
    }

    /// A fresh end-position snapshot ends at the composer, with no owned rows
    /// below it. Short frames do not imply the physical bottom was reached.
    pub fn checkComposerTail(view: *const regular.Screen) !void {
        try check(view.rows > 0 and view.rows <= view.grid.len);
        try check(view.row < view.rows and view.col < view.columns);
        for (view.grid[view.row + 1 ..]) |line| for (line) |byte| try check(byte == ' ');
    }

    pub fn checkStreamFooter(view: *const regular.Screen) !void {
        const warning = "Thinking setting not applied. Supported levels unknown.";
        const prefix = "Thinking setting not applied";
        try check(view.columns >= 2 and view.row >= 2 and view.rows <= view.grid.len and view.row < view.rows);
        const message: []const u8 = if (view.columns - 1 < prefix.len) "Thinking not applied" else if (view.columns - 1 < warning.len) prefix else warning;
        const clipped = message[0..@min(message.len, view.columns - 1)];
        try check(std.mem.eql(u8, std.mem.trimEnd(u8, &view.grid[view.row - 1], " "), clipped));
        var matches: usize = 0;
        for (view.grid[0..view.rows]) |line| {
            if (std.mem.indexOf(u8, &line, clipped) != null) matches += 1;
        }
        try check(matches == 1);
        try check(std.mem.trim(u8, &view.grid[view.row - 2], " ").len == 0);
    }

    /// Fixed-size replay only: resize cases check sequences, not terminal reflow.
    /// Each call returns an independent Driver-owned snapshot that stays valid
    /// until Driver.deinit, so before/after comparisons never alias.
    pub fn screen(self: *Driver) !*regular.Screen {
        const result = try self.screens.allocator().create(regular.Screen);
        result.* = .{ .columns = self.columns };
        try result.replay(self.output[0..self.used]);
        return result;
    }

    /// Candidate rows stay below prior output and directly above the composer.
    pub fn checkMenu(self: *Driver, candidate: []const u8, composer: []const u8) !void {
        const view = try self.screen();
        try check(view.count(regular.prior) == 1);
        try check(!view.visible("Commands") and !view.visible("Sign in or save an API key (API key)"));
        var prior_row: ?usize = null;
        var candidate_row: ?usize = null;
        var composer_row: ?usize = null;
        for (0..view.history_len + view.grid.len) |i| {
            const line = if (i < view.history_len) &view.history[i] else &view.grid[i - view.history_len];
            if (std.mem.indexOf(u8, line, regular.prior) != null) prior_row = i;
            if (std.mem.indexOf(u8, line, candidate) != null) candidate_row = i;
            if (std.mem.indexOf(u8, line, composer) != null) composer_row = i;
        }
        if (prior_row == null or candidate_row == null or composer_row == null) {
            std.debug.print("menu missing: prior={any} candidate={any} composer={any}\n", .{ prior_row, candidate_row, composer_row });
        }
        try check(prior_row != null and candidate_row != null and composer_row != null);
        try check(prior_row.? < candidate_row.? and candidate_row.? < composer_row.?);
        try check(composer_row.? - candidate_row.? <= 11); // Ten candidates plus the blank composer separator.
    }

    /// The selected provider (or local fixture endpoint) must be visible before
    /// Enter opens masked input. Mode changes intentionally drop batched bytes.
    pub fn openAuth(self: *Driver) !void {
        var start = self.used;
        try self.send("/login\r");
        try self.waitFrame(start, "Provider> ");
        start = self.used;
        try self.send("\r");
        try self.waitFrame(start, "API key>");
    }

    /// 向 master 写入 bytes，最长 2 秒；写缓冲满（写入返回 0）时先 drain，避免与应用互相阻塞。
    pub fn send(self: *Driver, bytes: []const u8) !void {
        var pos: usize = 0;
        const until = now() + 2000;
        while (pos < bytes.len and now() < until) {
            const n = c.write(self.master, bytes[pos..].ptr, bytes.len - pos);
            if (n > 0) pos += @intCast(n) else try self.drain(10);
        }
        try check(pos == bytes.len);
    }

    /// 持续 drain 指定毫秒，用于等待界面稳定（确保拿到完整帧，而不是只有帧头前缀）。
    pub fn quiet(self: *Driver, ms: i64) !void {
        const until = now() + ms;
        while (now() < until) try self.drain(10);
    }

    /// 等待子进程退出（最长 10 秒），并校验：退出码、终端 termios 与 fcntl 标志已恢复，输出中没有 OSC 52 剪贴板写入或测试密钥。
    pub fn finish(self: *Driver, expected: c_int) !void {
        const until = now() + 10000;
        while (self.owned and now() < until) try self.drain(20);
        try check(!self.owned);
        // waitpid 状态的退出码位于高 8 位，因此与 expected << 8 比较。
        if (self.status != expected << 8) {
            std.debug.print("Unexpected PTY wait status: {d} (expected {d})\n", .{ self.status, expected << 8 });
            return error.UnexpectedPtyExit;
        }

        try self.drain(0);

        var restored: abi.Termios = undefined;
        try check(abi.tcgetattr(self.slave, &restored) == 0);
        // Only Darwin's verified kernel-owned PENDIN/FWASWRITTEN bits are
        // normalized. Every other termios field and file flag stays strict.
        var original = self.original;
        original.lflag = abi.configuredLocalFlags(original.lflag);
        restored.lflag = abi.configuredLocalFlags(restored.lflag);
        try check(std.meta.eql(original, restored));
        const restored_flags = c.fcntl(self.slave, c.F.GETFL);
        try check(restored_flags >= 0);
        try check(posix_terminal.configuredFileFlags(restored_flags) == posix_terminal.configuredFileFlags(self.flags));

        // Regular TUI must never switch buffers, address absolute cells,
        // erase the display, or install a scrolling region (including resize).
        try regular.rejectFullscreen(self.output[0..self.used]);

        // 安全检查：应用不得输出 OSC 52 剪贴板序列，也不得泄露测试注入的密钥。
        try check(std.mem.indexOf(u8, self.output[0..self.used], "\x1b]52;") == null);
        const bytes = self.output[0..self.used];
        try check(std.mem.indexOf(u8, self.output[0..self.used], "fixture-secret-never-log") == null);
        try check(std.mem.indexOf(u8, bytes, "Session ID: ") == null);
        try check(std.mem.indexOf(u8, bytes, "Resume: ") == null);
        if (expected != 0) try check(std.mem.indexOf(u8, bytes, "Balance:") == null and std.mem.indexOf(u8, bytes, "Quota:") == null);
        if (expected == 0) if (latestSessionId(self.io, self.project)) |id| {
            // Test-only metadata for product fixtures; never a product output.
            std.debug.print("PTY_SESSION_ID={s}\n", .{id});
        };
    }

    /// 清理：若子进程仍归本驱动器所有，则 SIGKILL 进程组与进程本身，并在 2 秒内尝试回收；最后关闭两端 fd。
    pub fn deinit(self: *Driver) void {
        if (self.owned) {
            // The child remains unreaped, hence its PID/group cannot be reused.
            if (getpgid(self.pid) == self.pid) _ = kill(-self.pid, @backingInt(c.SIG.KILL));
            _ = kill(self.pid, @backingInt(c.SIG.KILL)); // Also covers failure before group setup.

            const until = now() + 2000;
            while (self.owned and now() < until) {
                const result = waitpid(self.pid, &self.status, c.W.NOHANG);
                if (result == self.pid or (result < 0 and c._errno().* == @backingInt(c.E.CHILD))) {
                    self.owned = false;
                    break;
                }
                if (result < 0 and c._errno().* != @backingInt(c.E.INTR)) break;
                // fd 为 -1 的 pollfd 会被 poll 忽略，因此这里充当 5 毫秒的休眠。
                var descriptors = [_]c.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
                _ = c.poll(&descriptors, 1, 5);
            }

            // 超时仍未确认回收时只打印警告，不再无限阻塞。
            if (self.owned) std.debug.print("PTY_CHILD_CLEANUP_UNCONFIRMED pid={d}\n", .{self.pid});
        }

        // PTY 两端的关闭与子进程是否回收无关，始终执行。
        _ = c.close(self.master);
        _ = c.close(self.slave);

        // All explicit snapshots and the polling scratch share this arena.
        self.scratch = null;
        self.screens.deinit();
    }
};

/// 读取必需的环境变量；缺失时返回 FixtureEnvironmentRequired。
pub fn required(init: std.process.Init, key: []const u8) ![]const u8 {
    return init.environ_map.get(key) orelse error.FixtureEnvironmentRequired;
}

pub const reset_bold = spinner_theme.reset ++ spinner_theme.strong;
pub const ProgressRange = enum { low, known_low, any };

fn takePrefix(rest: *[]const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, rest.*, prefix)) return false;
    rest.* = rest.*[prefix.len..];
    return true;
}

/// Require a neutral folder and an exact match of the displayed percentage
/// and its color for the same underlying occupancy.
pub fn progressTail(bytes: []const u8, block: []const u8, range: ProgressRange) !?[]const u8 {
    for (block) |ch| if (ch < 0x20 or ch > 0x7e) return null;
    var field = bytes;
    if (!takePrefix(&field, block)) return null;
    if (range != .known_low and takePrefix(&field, "\x1b[39m:--%")) return field;
    if (!takePrefix(&field, "\x1b[38;2;")) return null;

    const max_percent: usize = if (range == .any) 100 else 25;
    for (0..max_percent + 1) |percent| {
        var rest = field;
        const rgb = spinner_theme.progressTone(percent * 10);
        var buf: [24]u8 = undefined;
        if (takePrefix(&rest, try std.fmt.bufPrint(&buf, "{d};{d};{d}m:{d}%", .{ rgb[0], rgb[1], rgb[2], percent }))) return rest;
    }
    return null;
}

fn progressEnd(frame: []const u8, folder: []const u8, range: ProgressRange) !?[]const u8 {
    const gap = reset_bold ++ "@";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, frame, i, gap)) |pos| {
        i = pos + gap.len;
        if (try progressTail(frame[i..], folder, range)) |rest| return rest;
    }
    return null;
}

/// Exact configured-effort hues, not a visual guess from an animated request.
/// The caller supplies only one replay-validated, acknowledged frame.
pub fn settingsColorFrame(bytes: []const u8, level: []const u8, project: []const u8, range: ProgressRange) !bool {
    const color: []const u8 = if (std.mem.eql(u8, level, "off")) "\x1b[38;5;245m" else if (std.mem.eql(u8, level, "low")) "\x1b[38;5;115m" else if (std.mem.eql(u8, level, "high")) "\x1b[38;5;110m" else if (std.mem.eql(u8, level, "max")) "\x1b[38;5;182m" else return error.UnknownSettingsLevel;
    const at = std.mem.lastIndexOf(u8, bytes, "fixture-model") orelse return false;
    if (!std.mem.endsWith(u8, bytes[0..at], color) or
        !std.mem.endsWith(u8, bytes[0 .. at - color.len], "\x1b[1m")) return false;
    const rest = bytes[at + "fixture-model".len ..];
    if (!std.mem.startsWith(u8, rest, reset_bold ++ "@")) return false;
    const after = (try progressTail(rest[reset_bold.len + 1 ..], std.fs.path.basename(project), range)) orelse return false;
    return std.mem.startsWith(u8, after, reset_bold ++ spinner_theme.prompt_marker ++ ">" ++ spinner_theme.reset ++ " ");
}

// Whole-capture replay through the last ACK, not a suffix that loses native
// scrollback or an in-flight frame. Keep this large fixture off the stack.
pub fn approvalCancelScreen(d: *Driver, view: *regular.Screen) !void {
    const raw = d.output[0..d.used];
    const ack = std.mem.lastIndexOf(u8, raw, "\x1b[?25h") orelse return error.MissingApprovalCancelAck;
    view.* = .{ .columns = d.columns };
    try view.replay(raw[0 .. ack + "\x1b[?25h".len]);
}

// Confirmation controls are transient composer content, not transcript rows.
// These fixtures use a normal-width PTY, so both choices fit on the choice row.
pub fn checkConfirmationRow(view: *const regular.Screen, question: []const u8, selected: []const u8, other: []const u8) !void {
    try Driver.checkComposerTail(view);
    const row = &view.grid[view.row];
    try check(std.mem.indexOf(u8, row, question) != null);
    try check(std.mem.indexOf(u8, row, selected) != null);
    try check(std.mem.indexOf(u8, row, other) != null);
    try check(view.count(question) == 1);
    for (view.history[0..view.history_len]) |line| {
        try check(std.mem.indexOf(u8, &line, question) == null);
    }
}
pub extern "c" fn mkdir([*:0]const u8, c.mode_t) c_int;
pub extern "c" fn access([*:0]const u8, c_int) c_int;
