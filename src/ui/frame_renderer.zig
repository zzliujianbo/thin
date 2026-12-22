//! Render bounded terminal rows. Frame publication stays with the terminal writer.
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const presentation = @import("presentation.zig");
const Io = std.Io;

pub const ApprovalChoice = enum { allow_once, deny };
/// Fixed-width approval choices. The surrounding spaces belong to the inverse
/// block, so switching the selection never shifts either label.
pub const approval_allow_label = " Allow once ";
pub const approval_deny_label = " Deny ";

pub fn editorDisplay(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const safe = try text.sanitize(a, bytes, 256 * 1024);
    defer a.free(safe);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (safe) |byte| {
        if (byte == '\t') try out.appendSlice(a, "    ") else try out.append(a, byte);
    }
    return out.toOwnedSlice(a);
}

/// Complete rendered rows may clear the line before and after a colored
/// user message. Neither erase-to-end nor the surrounding SGR consumes cells.
pub fn rowWidth(row: []const u8) usize {
    var segments = std.mem.splitSequence(u8, row, "\x1b[K");
    var width: usize = 0;
    while (segments.next()) |segment| width += text.styledWidth(segment);
    return width;
}

pub fn fittingBytes(bytes: []const u8, columns: usize) usize {
    var at: usize = 0;
    var cells: usize = 0;
    while (at < bytes.len) {
        const cluster = text.nextCluster(bytes, at, cells);
        if (cells + cluster.width > columns) break;
        cells += cluster.width;
        at = cluster.end;
    }
    return at;
}

/// 顺序输出一行；row 只区别首行是否换行，不是绝对坐标。
/// 先写正文再擦除行尾残留：整行清屏会让批量刷新时每行都先空一瞬，造成闪屏。
/// 始终预留一列防止自动换行；空行仍从首列擦除，短行只擦除新内容之后的残留。
pub fn putStyled(writer: *Io.Writer, row: usize, line: []const u8) !void {
    if (row > 1) try writer.writeAll("\r\n");
    try writer.print("\x1b[0m{s}\x1b[0m\x1b[K", .{line});
}

pub const PanelMotion = union(enum) {
    heading: usize,
    action: struct { phase: usize, end: usize },
    thinking: usize,
    check: []const u8,
};

/// Layout has already bounded the row. Only decorate known spans in the
/// screened text, falling back to ordinary clipping if sanitization changed it.
pub fn putPanelLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize, motion: PanelMotion) !void {
    const safe = try text.sanitize(a, line, 65536);
    defer a.free(safe);
    if (!std.mem.eql(u8, safe, line) or std.mem.findAny(u8, safe, "\t\n") != null or text.width(safe) > columns)
        return putToneLine(writer, a, row, line, columns, theme.muted);
    var styled: Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    const w = &styled.writer;
    try w.writeAll(theme.muted);
    switch (motion) {
        .heading => |phase| {
            if (!std.mem.startsWith(u8, safe, "Background ") or !std.mem.endsWith(u8, safe, " active"))
                return putToneLine(writer, a, row, line, columns, theme.muted);
            const end = safe.len - "active".len;
            try presentation.writeSweep(w, safe[0.."Background".len], phase, .panel);
            try w.writeAll(safe["Background".len..end]);
            try w.writeAll(theme.activeTone(phase));
            try w.writeAll(safe[end..]);
        },
        .action => |action| {
            const start = "    ↳ ".len;
            if (action.end <= start or action.end > safe.len) return putToneLine(writer, a, row, line, columns, theme.muted);
            try w.writeAll(safe[0..start]);
            try presentation.writeSweep(w, safe[start..action.end], action.phase, .panel);
            try w.writeAll(safe[action.end..]);
        },
        .thinking => |bright| {
            if (!std.mem.endsWith(u8, safe, "...")) return putToneLine(writer, a, row, line, columns, theme.muted);
            try w.writeAll(safe[0 .. safe.len - 3]);
            for (0..3) |i| {
                try w.writeAll(if (i == bright) theme.panel_band[0] else theme.muted);
                try w.writeByte('.');
            }
        },
        .check => |tone| {
            if (!std.mem.startsWith(u8, safe, "    ✓")) return putToneLine(writer, a, row, line, columns, theme.muted);
            try w.writeAll(tone);
            try w.writeAll(safe[0.."    ✓".len]);
            try w.writeAll(theme.muted);
            try w.writeAll(safe["    ✓".len..]);
        },
    }
    try putStyled(writer, row, styled.written());
}

/// Only the terminal styling changes. Keep the Markdown writer's spans
/// and their glyphs, including the colors of links and inline code.
pub fn putAnswerLine(writer: *Io.Writer, line: []const u8) !void {
    var spans = std.mem.splitSequence(u8, line, theme.reset);
    while (spans.next()) |span| {
        if (span.len == 0) continue;
        try writer.writeAll(theme.reset ++ theme.answer);
        try writer.writeAll(if (std.mem.startsWith(u8, span, theme.heading)) span[theme.heading.len..] else span);
    }
    try writer.writeAll(theme.reset ++ "\x1b[K");
}

/// Only previews are italic. Withdrawn drafts and committed messages retain
/// the original input bytes and go through their normal renderers.
pub fn putQueueLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, entry: *const @import("../core/inbox.zig").Preview, columns: usize) !void {
    if (columns == 0) return putStyled(writer, row, "");
    const label = switch (entry.kind) {
        .steering => theme.tool_name ++ "S",
        .follow_up => theme.accent ++ "F",
    };
    const separator = " · ";
    const room = columns -| (1 + text.width(separator));
    if (room == 0) return putStyled(writer, row, label);

    // Clean untrusted text and clip by display cells before inserting SGR.
    var bytes = entry.bytes;
    const raw = bytes[0..entry.len];
    for (raw) |*byte| {
        if (byte.* == '\r' or byte.* == '\n' or byte.* == '\t') byte.* = ' ';
    }
    const safe = try text.sanitize(a, raw, 4096);
    defer a.free(safe);
    const body = safe[0..fittingBytes(safe, room)];
    if (body.len == 0) return putStyled(writer, row, label);
    const styled = try std.mem.concat(a, u8, &.{ label, theme.muted, separator, theme.queue_body, body });
    defer a.free(styled);
    try putStyled(writer, row, styled);
}

/// 按终端列宽截断一行后输出：先清理控制字符，再按字素簇累计显示宽度，超出列宽即停止。
/// Menu input prefixes are highlighted; typed text and secret masks stay in
/// the terminal default color. Clip/sanitize before adding trusted styles.
pub fn putCandidateLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, value: []const u8, columns: usize, tone: []const u8, checked: bool, emphasis: ?usize) !void {
    // Candidate modules already bound display cells and sanitize identifiers.
    // Do not reapply the generic 512-byte caption cap after adding the prefix:
    // that could hide a previously authorized multi-byte identifier suffix.
    const buffer = try text.sanitize(a, value, 4096);
    defer a.free(buffer);
    const safe = buffer[0..fittingBytes(buffer, columns)];
    const glyph = "✓";
    const styled = if (emphasis) |end| blk: {
        // Slash candidates tint only the command label; descriptions stay muted.
        const boundary = @min(end, safe.len);
        break :blk try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{ tone, safe[0..boundary], theme.muted, safe[boundary..], theme.reset });
    } else if (checked and safe.len >= 2 + glyph.len and std.mem.eql(u8, safe[2..][0..glyph.len], glyph))
        try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}{s}", .{ tone, safe[0..2], theme.success, glyph, tone, safe[2 + glyph.len ..], theme.reset })
    else
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ tone, safe, theme.reset });
    defer a.free(styled);
    try putStyled(writer, row, styled);
}

pub fn putInputLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, prefix: []const u8, value: []const u8, columns: usize) !void {
    const label = try presentation.singleLine(a, prefix, columns);
    defer a.free(label);
    const content = try presentation.singleLine(a, value, columns -| text.width(label));
    defer a.free(content);
    const styled = try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ theme.prompt_marker, label, theme.reset, content });
    defer a.free(styled);
    try putStyled(writer, row, styled);
}

pub fn putLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize) !void {
    try putToneLine(writer, a, row, line, columns, "");
}

/// Clip before styling and tint only the generated running marker, even when the
/// same character occurs in a session title or a command.
pub fn putRunningLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize, offset: usize, tone: []const u8, dot: theme.Dot) !void {
    const buffer = try text.sanitize(a, line, 65536);
    defer a.free(buffer);
    const first = std.mem.sliceTo(buffer, '\n');
    const safe = first[0..fittingBytes(first, columns)];
    const marker = presentation.running_glyph;
    const styled = if (offset < safe.len and std.mem.startsWith(u8, safe[offset..], marker))
        try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}" ++ theme.reset, .{ tone, safe[0..offset], dot.tone, dot.glyph, tone, safe[offset + marker.len ..] })
    else
        try std.fmt.allocPrint(a, "{s}{s}" ++ theme.reset, .{ tone, safe });
    defer a.free(styled);
    try putStyled(writer, row, styled);
}

/// Apply terminal inverse to the selected approval choice after layout, so the
/// block never changes measured width. The one-row form selects a fixed-width
/// segment; the narrow two-row form blocks the whole selected row.
pub fn styledApprovalChoice(a: std.mem.Allocator, line: []const u8, index: usize, line_count: usize, choice: ApprovalChoice) ![]const u8 {
    const allow_selected = choice == .allow_once;
    var start: usize = 0;
    var end: usize = line.len;
    if (line_count == 1) {
        if (allow_selected) {
            if (!std.mem.startsWith(u8, line, " " ++ approval_allow_label)) return line;
            start = 1;
            end = start + approval_allow_label.len;
        } else {
            if (!std.mem.endsWith(u8, line, approval_deny_label)) return line;
            start = line.len -| approval_deny_label.len;
        }
    } else if (line_count == 2) {
        if ((allow_selected and index != 0) or (!allow_selected and index != 1)) return line;
        if (!std.mem.eql(u8, line, if (allow_selected) approval_allow_label else approval_deny_label)) return line;
    } else return line;
    if (start >= end) return line;
    // One reserved cell per choice on a shared row. The marker stays
    // visible without colour and cannot change the measured geometry.
    const marker = line_count == 1 and start > 0;
    return std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}", .{
        line[0 .. start - @intFromBool(marker)],                     if (marker) ">" else "",
        if (allow_selected) theme.approval_allow else theme.reverse, line[start..end],
        theme.reset,                                                 line[end..],
    });
}

pub fn putToneLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize, tone: []const u8) !void {
    const safe = try text.sanitize(a, line, 65536);
    var pos: usize = 0;
    var width: usize = 0;
    // 只显示第一行；按字素簇累计宽度（而非字节），宽字符不会被截成半个。
    while (pos < safe.len and safe[pos] != '\n') {
        const cluster = text.nextCluster(safe, pos, width);
        if (width + cluster.width > columns) break;
        width += cluster.width;
        pos = cluster.end;
    }
    const styled = try std.fmt.allocPrint(a, "{s}{s}", .{ tone, safe[0..pos] });
    try putStyled(writer, row, styled);
}
