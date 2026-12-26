//! Small, local-only slash suggestions. No command execution or terminal I/O.
const std = @import("std");
const text = @import("text.zig");

pub const Command = enum { model, auth, logout, compact, settings, new_session, @"resume", cd, review, jobs, usage, retry, agents, memory, todo, quick, help, rename };
pub const Item = struct { command: Command, value: []const u8, arguments: []const u8 = "", description: []const u8 };
pub const items = [_]Item{
    .{ .command = .model, .value = "/model", .arguments = "[exact-id|--refresh]", .description = "Select model" },
    .{ .command = .auth, .value = "/login", .description = "Sign in or save an API key" },
    .{ .command = .logout, .value = "/logout", .description = "Sign out of a provider" },
    .{ .command = .compact, .value = "/compact", .description = "Summarize older messages" },
    .{ .command = .settings, .value = "/settings", .description = "Global settings" },
    .{ .command = .new_session, .value = "/new", .description = "Start a new session" },
    .{ .command = .@"resume", .value = "/resume", .description = "Resume saved session" },
    .{ .command = .cd, .value = "/cd", .arguments = "[path]", .description = "Show or change project directory" },
    .{ .command = .review, .value = "/review", .arguments = "[git]", .description = "Review changes" },
    .{ .command = .jobs, .value = "/jobs", .description = "List running background jobs" },
    .{ .command = .usage, .value = "/usage", .description = "Show session tokens and account usage" },
    .{ .command = .retry, .value = "/retry", .description = "Retry or continue a failed request" },
    .{ .command = .agents, .value = "/agents", .description = "View active and recent subagents" },
    .{ .command = .memory, .value = "/memory", .description = "Browse and search project memory" },
    .{ .command = .todo, .value = "/todo", .arguments = "[clear]", .description = "View or clear the session plan" },
    .{ .command = .quick, .value = "/q", .arguments = "question", .description = "Ask once without changing the task" },
    .{ .command = .help, .value = "/help", .arguments = "[search]", .description = "Search commands and shortcuts" },
    .{ .command = .rename, .value = "/rename", .arguments = "title", .description = "Rename this session" },
};

/// Session management is only offered when a remote adapter is attached; the
/// local foreground mode never advertises commands it cannot execute.
pub fn sessionOnly(command: Command) bool {
    return switch (command) {
        .model, .auth, .logout, .compact, .settings, .review, .jobs, .usage, .retry, .agents, .memory, .quick, .todo, .help => false,
        else => true,
    };
}

pub const Matches = struct {
    commands: [items.len]Command = undefined,
    len: usize = 0,
};

comptime {
    for (items, 0..) |item, index| {
        if (@backingInt(item.command) != index) @compileError("slash menu must match Command order");
    }
}

pub fn info(command: Command) Item {
    return items[@backingInt(command)];
}

/// Bytes occupied by the command token and its optional argument synopsis,
/// including the two-cell selection prefix. Used to tint only that part of a
/// selected candidate row; the description keeps the muted tone.
pub fn labelBytes(command: Command) usize {
    const item = info(command);
    return 2 + item.value.len + if (item.arguments.len != 0) 1 + item.arguments.len else 0;
}

/// Only a single slash token at the beginning of the editor is a command.
/// An unfinished paste has no choices; after its terminator the same token
/// produces the same choices as typing. Confirmation is owned by the UI.
pub fn suggestions(value: []const u8, cursor: usize, paste_in_progress: bool) Matches {
    var result: Matches = .{};
    if (paste_in_progress or value.len == 0 or cursor != value.len or value[0] != '/') return result;
    for (value[1..]) |byte| if (!std.ascii.isAlphabetic(byte)) return result;
    for (items) |item| {
        var at: usize = 1;
        for (item.value[1..]) |byte| {
            if (at < value.len and std.ascii.toLower(byte) == std.ascii.toLower(value[at])) at += 1;
        }
        if (at != value.len) continue;
        result.commands[result.len] = item.command;
        result.len += 1;
    }
    return result;
}

/// Rendered dropdown lines; owned by the caller (freed like model_picker rows).
pub const Rows = struct {
    lines: []const []const u8,
    selected_line: ?usize = null,
    can_confirm: bool = false,
    /// Index of the first rendered candidate; `labelBytes` turns it into the
    /// per-row command tint boundary without another allocation.
    start: usize = 0,
};

/// Only candidate rows, capped at ten and `max_rows`; each row is clipped
/// to `columns` display cells so a narrow terminal cannot overflow.
pub fn rows(a: std.mem.Allocator, matches: Matches, selected: usize, columns: usize, max_rows: usize) !Rows {
    return localizedRows(a, matches, selected, columns, max_rows, false);
}

pub fn localizedRows(a: std.mem.Allocator, matches: Matches, selected: usize, columns: usize, max_rows: usize, zh: bool) !Rows {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| a.free(line);
        lines.deinit(a);
    }
    if (max_rows == 0 or matches.len == 0) return .{ .lines = try lines.toOwnedSlice(a) };
    var label_width: usize = 0;
    for (matches.commands[0..matches.len]) |command| {
        const item = info(command);
        const width = text.width(item.value) + if (item.arguments.len != 0) 1 + text.width(item.arguments) else @as(usize, 0);
        label_width = @max(label_width, width);
    }
    const selected_ = @min(selected, matches.len - 1);
    const count = @min(matches.len, @min(max_rows, 10));
    const start = @min(selected_ -| (count / 2), matches.len - count);
    for (matches.commands[start .. start + count], start..) |command, index| {
        const item = info(command);
        var raw: std.Io.Writer.Allocating = .init(a);
        defer raw.deinit();
        // Allocating's only write failure is allocation failure.
        raw.writer.writeAll(if (index == selected_) "> " else "  ") catch return error.OutOfMemory;
        raw.writer.writeAll(item.value) catch return error.OutOfMemory;
        if (item.arguments.len != 0) {
            raw.writer.writeByte(' ') catch return error.OutOfMemory;
            raw.writer.writeAll(item.arguments) catch return error.OutOfMemory;
        }
        const width = text.width(item.value) + if (item.arguments.len != 0) 1 + text.width(item.arguments) else @as(usize, 0);
        raw.writer.splatByteAll(' ', label_width - width + 2) catch return error.OutOfMemory;
        raw.writer.writeAll(description(item, zh)) catch return error.OutOfMemory;
        const line = try singleLine(a, raw.written(), columns);
        errdefer a.free(line);
        try lines.append(a, line);
    }
    return .{
        .lines = try lines.toOwnedSlice(a),
        .selected_line = if (count != 0) selected_ - start else null,
        .can_confirm = count != 0 and columns >= 2 + text.width(info(matches.commands[selected_]).value),
        .start = start,
    };
}

/// Width-clipped single line without terminal escape sequences.
fn singleLine(a: std.mem.Allocator, raw: []const u8, columns: usize) ![]const u8 {
    if (columns == 0) return a.dupe(u8, "");
    // Rows are built from static single-line command metadata (no tabs).
    return a.dupe(u8, raw[0..text.fitBytes(raw, columns)]);
}

pub const Menu = struct {
    selected: usize = 0,
    generation: u64 = 1,
    state: enum { open, dismissed, completed } = .open,

    pub fn changed(self: *Menu) void {
        self.selected = 0;
        self.state = .open;
        self.generation +%= 1;
    }
    pub fn dismiss(self: *Menu) void {
        self.state = .dismissed;
        self.generation +%= 1;
    }
    pub fn move(self: *Menu, down: bool, count: usize) void {
        if (count == 0) return;
        self.selected = @min(self.selected, count - 1);
        self.selected = if (down) (self.selected + 1) % count else if (self.selected == 0) count - 1 else self.selected - 1;
        self.generation +%= 1;
    }
    pub fn choice(self: *const Menu, matches: Matches) ?Command {
        if (self.state != .open or matches.len == 0) return null;
        return matches.commands[@min(self.selected, matches.len - 1)];
    }
};

pub fn category(command: Command, zh: bool) []const u8 {
    return switch (command) {
        .auth, .logout => if (zh) "账户" else "Account",
        .new_session, .@"resume", .rename, .cd, .compact, .memory => if (zh) "会话" else "Session",
        .settings, .model => if (zh) "设置" else "Settings",
        .review, .retry, .todo, .quick, .agents, .jobs => if (zh) "任务" else "Task",
        .help, .usage => if (zh) "信息" else "Info",
    };
}

pub fn description(item: Item, chinese: bool) []const u8 {
    if (!chinese) return item.description;
    return switch (item.command) {
        .model => "选择模型或刷新目录",
        .auth => "登录或保存密钥",
        .logout => "退出指定服务商",
        .compact => "压缩对话上下文",
        .settings => "全局设置与显示偏好",
        .new_session => "开始新会话",
        .@"resume" => "搜索并恢复会话",
        .cd => "查看或切换项目目录",
        .review => "审查改动",
        .jobs => "查看后台作业",
        .usage => "查看用量与账户额度",
        .retry => "重试或继续上次请求",
        .agents => "查看子任务",
        .memory => "浏览和搜索项目记忆",
        .todo => "查看或清空任务清单",
        .quick => "独立快问",
        .help => "搜索命令和快捷键",
        .rename => "重命名当前会话",
    };
}

pub const shortcuts = [_][2][]const u8{
    .{ "Ctrl+P  Search input history", "Ctrl+P  搜索输入历史" },
    .{ "Up / Down  Recall input at start of draft", "↑ / ↓  在草稿开头浏览历史输入" },
    .{ "Tab  Complete command or accept suggestion", "Tab  补全命令或采纳建议" },
    .{ "Shift+Tab  Cycle thinking level", "Shift+Tab  切换思考档位" },
    .{ "Ctrl+R  Toggle reasoning", "Ctrl+R  切换思考显示" },
    .{ "Ctrl+T  Toggle Todo list", "Ctrl+T  折叠或展开清单" },
    .{ "Enter  Send or steer the running task", "Enter  发送消息或补充当前任务" },
    .{ "Alt+Enter  Queue for the next turn", "Alt+Enter  排到下一轮" },
    .{ "Ctrl+J  Insert a newline", "Ctrl+J  换行" },
    .{ "Ctrl+A / Ctrl+E  Start or end of input", "Ctrl+A / Ctrl+E  跳到输入开头或末尾" },
    .{ "Ctrl+U / Ctrl+K  Delete before or after cursor", "Ctrl+U / Ctrl+K  删除光标前或后的文字" },
    .{ "Ctrl+B / Ctrl+F  Move left or right", "Ctrl+B / Ctrl+F  左移或右移光标" },
    .{ "Ctrl+W  Delete previous word", "Ctrl+W  删除前一个词" },
    .{ "Ctrl+C  Review stop or clear queue", "Ctrl+C  确认停止任务或清空队列" },
    .{ "Ctrl+D  Exit or detach on empty input", "Ctrl+D  空输入时退出或断开" },
    .{ "Esc  Close menu or withdraw newest queued input", "Esc  关闭菜单或撤回最近排队消息" },
    .{ "!command  Run a local command", "!命令  运行本地命令" },
};
