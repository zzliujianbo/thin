//! Local presentation only. The connection owner saves and publishes settings.
const std = @import("std");
const text = @import("text.zig");
const time = @import("settings_time.zig");
const provider = @import("provider_picker.zig");
const cfg = @import("../core/config.zig");
pub const Key = @import("../core/settings.zig").Key;
pub const Menu = provider.Picker;
pub const labels = [_][]const u8{
    "Auto compaction", "Command timeout", "Request timeout",
    "Image model",     "Proxy",           "Suggestion model",
    "Display",
};
/// Bounded endpoint text buffer: host/port, [IPv6]:port or a borrowed address.
pub const endpoint_buffer_bytes = cfg.max_proxy_endpoint_bytes + 8;
pub const count = labels.len;
pub const display_index = labels.len - 1;
const chinese_labels = [_][]const u8{ "自动压缩", "命令超时", "请求超时", "图片模型", "代理", "建议模型", "显示偏好" };
const chinese_descriptions = [_][]const u8{ "自动生成摘要，仍可使用 /compact", "命令超时，单位秒", "每次请求的超时时间，单位秒", "通过独立服务读取图片", "设置代理地址和路由", "选择输入建议使用的模型", "主题、动画、提示音、思考、工具输出和语言" };
pub const Snapshot = struct {
    chinese: bool = false,
    image_enabled: bool = false,
    image_model: ?[]const u8 = null,
    suggestion_model: ?[]const u8 = null,
    /// Owner-published proxy host/port state; never inferred from the model list.
    proxy_configured: bool = false,
    /// Bare host (IPv6 without brackets); null means no proxy endpoint exists.
    proxy_address: ?[]const u8 = null,
    proxy_port: u16 = 0,
    proxy_model_count: usize = 0,
    global_settings_available: bool = true,
    limits: cfg.Limits = .{},
};
pub fn preferenceKey(selected: usize) ?Key {
    return switch (selected) {
        0 => .compaction_enabled,
        1 => .command_timeout_ms,
        2 => .request_timeout_ms,
        else => null,
    };
}
pub fn label(selected: usize) []const u8 {
    return if (selected < labels.len) labels[selected] else "";
}
/// Owner-published endpoint text; IPv6 is bracketed so the port stays unambiguous.
pub fn formatEndpoint(buffer: *[endpoint_buffer_bytes]u8, state: Snapshot) ![]const u8 {
    const address = state.proxy_address orelse return if (state.chinese) "未设置" else "Not configured";
    if (state.proxy_port == 0) return address;
    if (std.mem.findScalar(u8, address, ':') != null) return std.fmt.bufPrint(buffer, "[{s}]:{d}", .{ address, state.proxy_port });
    return std.fmt.bufPrint(buffer, "{s}:{d}", .{ address, state.proxy_port });
}

/// Borrowed display values; rows renders exact copied numeric values, with units.
pub fn value(state: Snapshot, selected: usize) []const u8 {
    return switch (selected) {
        0 => if (state.limits.compaction_enabled) (if (state.chinese) "开" else "on") else (if (state.chinese) "关" else "off"),
        1, 2 => "s",
        3 => if (!state.image_enabled) (if (state.chinese) "关" else "Off") else state.image_model orelse (if (state.chinese) "未设置" else "Not set"),
        // rows formats the exact endpoint text; empty means "formatted there".
        4 => if (state.proxy_address == null) "Not configured" else "",
        5 => state.suggestion_model orelse (if (state.chinese) "跟随当前任务" else @import("settings_model_picker.zig").Fallback.current_task.label()),
        else => "",
    };
}
pub fn description(selected: usize) []const u8 {
    return switch (selected) {
        0 => "Controls automatic summaries. /compact and input limits still apply.",
        1 => "Command timeout in s (up to 3 decimals).",
        2 => "Timeout per model request in seconds, e.g. 2.5",
        3 => "Read images through a separate helper returning text. Off unless explicitly selected.",
        4 => "Configure the proxy address and exact model routes. A new session applies it.",
        display_index => "Theme, animation, bell, reasoning, tool details and language.",
        5 => "Follow the task model (DeepSeek prefers Flash) or choose a model.",
        else => "",
    };
}
pub const Rows = struct {
    lines: []const []const u8,
    selected_line: ?usize = null,
    can_confirm: bool = false,
    /// Identity of the model list as rendered; absent for non-picker rows.
    picker_fingerprint: ?[32]u8 = null,
};
fn renderedValue(state: Snapshot, selected: usize, buffer: *[32]u8) ![]const u8 {
    return switch (selected) {
        1 => try time.format(buffer, state.limits.command_timeout_ms),
        2 => try time.format(buffer, state.limits.request_timeout_ms),
        else => value(state, selected),
    };
}
pub fn rows(a: std.mem.Allocator, menu: Menu, state: Snapshot, columns: usize, max_rows: usize) !Rows {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    if (max_rows == 0) return .{ .lines = try out.toOwnedSlice(a) };
    const selected = @min(menu.selected, labels.len - 1);
    const visible = @min(max_rows, labels.len);
    const start = @min(selected -| (visible / 2), labels.len - visible);
    var label_width: usize = 0;
    const localized = if (state.chinese) chinese_labels else labels;
    for (localized) |item| label_width = @max(label_width, text.width(item));
    const padding = "                                ";
    var complete = false;
    for (start..start + visible) |index| {
        var buffer: [32]u8 = undefined;
        var endpoint: [endpoint_buffer_bytes]u8 = undefined;
        const v = if (index == 4) try formatEndpoint(&endpoint, state) else try renderedValue(state, index, &buffer);
        const gap = label_width - text.width(localized[index]);
        const raw = try std.fmt.allocPrint(a, "{s}{s}{s}  {s}", .{ if (index == selected) "> " else "  ", localized[index], padding[0..gap], v });
        defer a.free(raw);
        // Opening a submenu never saves the displayed value.
        if (index == selected) complete = if (preferenceKey(index) == null)
            2 + text.width(localized[index]) <= columns
        else
            text.width(raw) <= columns;
        try text.appendClippedRow(a, &out, raw, columns);
    }
    if (max_rows > out.items.len) try text.appendClippedRow(a, &out, if (state.chinese) chinese_descriptions[selected] else description(selected), columns);
    if (max_rows > out.items.len) try text.appendClippedRow(a, &out, if (state.chinese) "↑↓ 选择  Enter 更改  ← 返回  Esc 关闭" else "Up/Down select  Enter change  Left back  Esc close", columns);
    if (!state.global_settings_available and max_rows > out.items.len) try text.appendClippedRow(a, &out, if (state.chinese) "全局设置不可用，仍可修改显示偏好" else "Only display preferences are available", columns);
    return .{
        .lines = try out.toOwnedSlice(a),
        .selected_line = selected - start,
        .can_confirm = (state.global_settings_available or selected == display_index) and menu.selected < labels.len and complete,
    };
}
/// Second level: the endpoint editor and the existing model multi-select.
pub const proxy_labels = [_][]const u8{ "Address", "Models" };

pub fn proxyLabel(selected: usize) []const u8 {
    return if (selected < proxy_labels.len) proxy_labels[selected] else "";
}

/// Borrowed display values; the endpoint text itself is formatted by proxyRows.
pub fn proxyValue(state: Snapshot, selected: usize) []const u8 {
    return switch (selected) {
        0 => if (state.proxy_address == null) "Not configured" else "",
        1 => if (state.proxy_model_count == 0) "Off" else "",
        else => "",
    };
}

/// Both rows open a child; a missing endpoint never hides the row that can fix
/// it, and the model row itself reports why saving is disabled.
pub fn proxyRows(a: std.mem.Allocator, menu: Menu, state: Snapshot, columns: usize, max_rows: usize) !Rows {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    if (max_rows == 0) return .{ .lines = try out.toOwnedSlice(a) };
    const selected = @min(menu.selected, proxy_labels.len - 1);
    const visible = @min(max_rows, proxy_labels.len);
    const start = @min(selected -| (visible / 2), proxy_labels.len - visible);
    var label_width: usize = 0;
    const localized = if (state.chinese) [_][]const u8{ "地址", "模型" } else proxy_labels;
    for (localized) |item| label_width = @max(label_width, text.width(item));
    const padding = "        ";
    var complete = false;
    for (start..start + visible) |index| {
        var endpoint: [endpoint_buffer_bytes]u8 = undefined;
        var counted: [32]u8 = undefined;
        const v = switch (index) {
            0 => try formatEndpoint(&endpoint, state),
            1 => if (state.proxy_model_count == 0) (if (state.chinese) "关" else "Off") else if (state.chinese) try std.fmt.bufPrint(&counted, "已选 {d} 项", .{state.proxy_model_count}) else try std.fmt.bufPrint(&counted, "{d} selected", .{state.proxy_model_count}),
            else => proxyValue(state, index),
        };
        const gap = label_width - text.width(localized[index]);
        const raw = try std.fmt.allocPrint(a, "{s}{s}{s}  {s}", .{ if (index == selected) "> " else "  ", localized[index], padding[0..gap], v });
        defer a.free(raw);
        // Opening a child never requires the (unsaved) value to fit.
        if (index == selected) complete = 2 + text.width(localized[index]) <= columns;
        try text.appendClippedRow(a, &out, raw, columns);
    }
    if (max_rows > out.items.len) try text.appendClippedRow(a, &out, if (state.chinese) "↑↓ 选择  Enter 打开  ← 或 Esc 返回" else "Up/Down select  Enter open  Left/Esc back", columns);
    return .{
        .lines = try out.toOwnedSlice(a),
        .selected_line = selected - start,
        .can_confirm = state.global_settings_available and menu.selected < proxy_labels.len and complete,
    };
}

pub fn displayRows(a: std.mem.Allocator, menu: Menu, prefs: @import("display_preferences.zig").Preferences, columns: usize, max_rows: usize) !Rows {
    const zh = prefs.chinese;
    const names = if (zh) [_][]const u8{ "主题", "动画", "完成提示音", "显示思考", "工具输出", "界面语言" } else [_][]const u8{ "Theme", "Animations", "Completion bell", "Show reasoning", "Tool output", "Language" };
    const on: []const u8 = if (zh) "开" else "On";
    const off: []const u8 = if (zh) "关" else "Off";
    const values = [_][]const u8{
        if (prefs.light) (if (zh) "浅色" else "Light") else (if (zh) "深色" else "Dark"),
        if (prefs.animations) on else off,
        if (prefs.bell) on else off,
        if (prefs.reasoning) on else off,
        if (prefs.detailed) (if (zh) "详细" else "Detailed") else (if (zh) "精简" else "Compact"),
        if (zh) "中文" else "English",
    };
    const visible = @min(names.len, max_rows);
    if (visible == 0) return .{ .lines = &.{} };
    const start = @min(menu.selected -| (visible / 2), names.len - visible);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    var complete = false;
    for (start..start + visible) |i| {
        const raw = try std.fmt.allocPrint(a, "{s}{s}{s}  {s}", .{ if (i == menu.selected) "> " else "  ", names[i], "                "[0..(if (zh) @as(usize, 10) else 16) -| text.width(names[i])], values[i] });
        defer a.free(raw);
        if (i == menu.selected) complete = text.width(raw) <= columns;
        try text.appendClippedRow(a, &out, raw, columns);
    }
    if (max_rows > visible) try text.appendClippedRow(a, &out, if (zh) "Enter 切换并保存  ← 返回  Esc 关闭" else "Enter Toggle and save  Left Back  Esc Close", columns);
    return .{ .lines = try out.toOwnedSlice(a), .selected_line = menu.selected - start, .can_confirm = complete };
}
