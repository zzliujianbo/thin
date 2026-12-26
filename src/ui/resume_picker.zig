//! Searchable session, help and input history lists with shared keyboard navigation.
const std = @import("std");
const session = @import("session_client.zig");
const metadata = @import("../core/session_metadata.zig");
const presentation = @import("presentation.zig");
const text = @import("text.zig");

const git_review = @import("git_review.zig");

// The two navigation lists share the same input owner and frame confirmation.
// Git rows and their project path live together until the picker closes.
pub const GitList = struct { arena: std.heap.ArenaAllocator, project: []const u8, commits: []const git_review.Commit };

pub const Kind = enum { sessions, help, history };
pub const Picker = struct {
    kind: Kind = .sessions,
    chinese: bool = false,
    paste_lossy: bool = false,
    terminal_paste_id: ?u64 = null,
    shortcut_start: usize = 0,
    entries: std.ArrayList([]u8) = .empty,
    query: [256]u8 = undefined,
    len: usize = 0,
    matches: std.ArrayList(usize) = .empty,

    sessions: []session.SavedSession = &.{},
    git: ?GitList = null,
    selected: usize = 0,
    generation: u64 = 1,
    epoch: u64,
    session_id: ?[32]u8,
    launcher: ?[]u8,

    pub fn add(self: *Picker, a: std.mem.Allocator, label: []const u8) !void {
        try self.entries.ensureUnusedCapacity(a, 1);
        self.entries.appendAssumeCapacity(try a.dupe(u8, label));
    }

    pub fn source(self: *const Picker, index: usize) usize {
        return if (self.len == 0) index else self.matches.items[index];
    }

    fn matchesQuery(self: *const Picker, index: usize, current_project: ?[]const u8) bool {
        var words = std.mem.tokenizeScalar(u8, self.query[0..self.len], ' ');
        while (words.next()) |part| {
            if (self.kind == .sessions) {
                const row = &self.sessions[index];
                if (std.ascii.findIgnoreCase(row.title.text(), part) == null and
                    std.ascii.findIgnoreCase(&row.id, part) == null and
                    std.ascii.findIgnoreCase(row.project orelse current_project orelse "", part) == null) return false;
            } else if (std.ascii.findIgnoreCase(self.entries.items[index], part) == null) return false;
        }
        return true;
    }

    pub fn filter(self: *Picker, a: std.mem.Allocator, event: @import("input.zig").Event, current_project: ?[]const u8) !void {
        if (self.paste_lossy and event == .text) return;
        self.paste_lossy = false;
        errdefer self.paste_lossy = true;
        const count = if (self.kind == .sessions) self.sessions.len else self.entries.items.len;
        try self.matches.ensureTotalCapacity(a, count);
        switch (event) {
            .text => |v| {
                // A clipboard line ending is a word boundary, never a confirmation.
                // Ignore leading pasted whitespace without moving the highlight.
                const separator = v.pasted and v.value.len == 1 and (v.value[0] == '\n' or v.value[0] == '\t' or v.value[0] == ' ');
                if (separator and (self.len == 0 or self.query[self.len - 1] == ' ')) return;
                const value = if (separator) " " else v.value;
                if (self.len + value.len > self.query.len) return error.InputLimit;
                for (value) |b| if (b < 32 or b == 127) return error.InvalidInput;
                @memcpy(self.query[self.len..][0..value.len], value);
                self.len += value.len;
            },
            .backspace => {
                var start: usize = 0;
                while (start < self.len) {
                    const next = text.nextCluster(self.query[0..self.len], start, 0).end;
                    if (next == self.len) break;
                    start = next;
                }
                self.len = start;
            },
            .clear, .kill_start => self.len = 0,
            else => return,
        }
        self.selected = 0;
        self.matches.clearRetainingCapacity();
        if (self.len != 0) for (0..count) |i| {
            if (self.matchesQuery(i, current_project)) self.matches.appendAssumeCapacity(i);
        };
    }

    pub fn deinit(self: *Picker, a: std.mem.Allocator) void {
        std.crypto.secureZero(u8, &self.query);
        for (self.entries.items) |entry| {
            std.crypto.secureZero(u8, entry);
            a.free(entry);
        }
        self.entries.deinit(a);
        self.matches.deinit(a);
        if (self.git) |*list| list.arena.deinit() else metadata.freeSavedSessions(a, self.sessions);
        if (self.launcher) |value| a.free(value);
    }
    pub fn itemCount(self: *const Picker) usize {
        if (self.paste_lossy) return 0;
        if (self.len != 0) return self.matches.items.len;
        if (self.kind != .sessions) return self.entries.items.len;
        return if (self.git) |list| list.commits.len else self.sessions.len;
    }
    pub fn move(self: *Picker, down: bool) void {
        const len = self.itemCount();
        if (len == 0) return;
        self.selected = if (down) (self.selected + 1) % len else if (self.selected == 0) len - 1 else self.selected - 1;
    }
};

extern "c" fn thin_local_minute(seconds: i64, out: *[17]u8) c_int;

fn savedTime(buffer: *[17]u8, milliseconds: i64) []const u8 {
    if (milliseconds < -62135596800000 or milliseconds > 253402300799999 or
        thin_local_minute(@divFloor(milliseconds, 1000), buffer) == 0) return "time unavailable";
    return buffer[0..16];
}

// Never show half of a mark or displace the last visible title glyph.
fn badgeFits(label: []const u8, room: usize, badge: []const u8) bool {
    return text.hasVisibleGlyph(label[0..text.fitBytes(label, room -| text.width(badge))]);
}

const Badge = struct { text: []const u8 = "", running: bool = false };

fn activityBadge(state: @FieldType(session.SavedSession, "activity"), label: []const u8, room: usize) Badge {
    const attached = "  Attached";
    switch (state) {
        .none => return .{},
        .unknown, .attached => {
            const mark = if (state == .unknown) "  Unknown" else attached;
            return .{ .text = if (badgeFits(label, room, mark)) mark else "" };
        },
        .running => {
            const mark = "  " ++ presentation.running_glyph ++ " Running";
            return if (badgeFits(label, room, mark)) .{ .text = mark, .running = true } else .{};
        },
        .running_attached => {
            // Shorten the combined mark before shortening the title. Every
            // form still conveys both facts; if even the shortest won't fit, omit it.
            const prefix = "  " ++ presentation.running_glyph;
            for ([_][]const u8{ prefix ++ " Running · Attached", prefix ++ " Attached", prefix ++ " A" }, 0..) |mark, i| {
                if (if (i == 2) badgeFits(label, room, mark) else text.width(label) + text.width(mark) <= room)
                    return .{ .text = mark, .running = true };
            }
            return .{};
        },
    }
}

const row_limit = 10;
pub const Rows = struct {
    lines: []const []const u8 = &.{},
    selected_line: ?usize = null,
    can_confirm: bool = false,
    running_visible: bool = false,
    // Byte positions in the sanitized rows. A title may contain the same glyph.
    marker_offsets: [row_limit]usize = @splat(0),
};
pub fn rows(a: std.mem.Allocator, picker: *const Picker, columns: usize, max_rows: usize, current_project: ?[]const u8) !Rows {
    const count = @min(picker.itemCount(), @min(max_rows, row_limit));
    if (count == 0) {
        if (max_rows == 0) return .{};
        if (picker.paste_lossy) return .{ .lines = if (picker.chinese) &.{"搜索内容过长或无效，按 Ctrl+U 清空"} else &.{"Invalid or too long search. Ctrl+U clears"} };
        if (picker.len != 0) return .{ .lines = if (picker.chinese) &.{"没有匹配项"} else &.{"No matches"} };
        return .{};
    }
    const selected = @min(picker.selected, picker.itemCount() - 1);
    const start = @min(selected -| (count / 2), picker.itemCount() - count);
    const lines = try a.alloc([]const u8, count);
    var result = Rows{ .lines = lines, .selected_line = selected - start };
    if (picker.git) |list| {
        for (list.commits[start..][0..count], 0..) |item, i| {
            const marker: []const u8 = if (start + i == selected) "> " else "  ";
            const raw = try std.fmt.allocPrint(a, "{s}{s} {s} {s}", .{ marker, item.id[0..12], item.date, item.subject });
            lines[i] = raw[0..text.fitBytes(raw, columns)];
        }
        return .{ .lines = lines, .selected_line = selected - start, .can_confirm = columns >= 14 };
    }
    if (picker.kind != .sessions) {
        for (lines, 0..) |*line, i| {
            const label = picker.entries.items[picker.source(start + i)];
            const safe = try presentation.singleLine(a, label, columns -| 2);
            line.* = try std.fmt.allocPrint(a, "{s}{s}", .{ if (start + i == selected) "> " else "  ", safe });
            if (start + i == selected) result.can_confirm = text.hasVisibleGlyph(safe);
        }
        return result;
    }
    for (0..count) |index| {
        const item = picker.sessions[picker.source(start + index)];
        const title = item.title.text();
        // The painter sanitizes before clipping. Measure those same glyphs,
        // not zero-width format controls that become visible replacements.
        const safe = try text.sanitize(a, title, 4096);
        const label = if (text.hasVisibleGlyph(title) and text.hasVisibleGlyph(safe)) safe else item.id[0..8];
        var stamp_buffer: [17]u8 = undefined;
        const stamp = savedTime(&stamp_buffer, item.modified_ms);
        const marker: []const u8 = if (start + index == selected) "> " else "  ";
        const room = columns -| marker.len;
        const badge = activityBadge(item.activity, label, room);
        var label_room = room - text.width(badge.text);
        const folder: ?[]const u8 = if (item.project orelse current_project) |project| blk: {
            const leaf = std.fs.path.basename(project);
            const folder_room = if (badge.text.len == 0) (room -| 2) / 2 else label_room -| text.width(label) -| 2;
            const folder = try presentation.singleLine(a, if (leaf.len == 0) project else leaf, folder_room);
            // Rows without marks retain their existing project reservation.
            if (badge.text.len == 0 and room >= 6) label_room -= 2 + text.width(folder);
            break :blk folder;
        } else null;
        const visible = label[0..text.fitBytes(label, label_room)];
        if (badge.running) {
            result.running_visible = true;
            result.marker_offsets[index] = marker.len + visible.len + "  ".len;
        }
        const raw = if (folder) |name|
            try std.fmt.allocPrint(a, "{s}{s}{s}  {s}  {s}", .{ marker, visible, badge.text, name, stamp })
        else
            try std.fmt.allocPrint(a, "{s}{s}{s}  {s}", .{ marker, if (badge.text.len == 0) label else visible, badge.text, stamp });
        const row = if (picker.len != 0 and columns >= text.width(raw) + 10)
            try std.fmt.allocPrint(a, "{s}  {s}", .{ raw, item.id[0..8] })
        else
            raw;
        lines[index] = row[0..text.fitBytes(row, columns)];
        if (start + index == selected) result.can_confirm = text.hasVisibleGlyph(visible);
    }
    return result;
}
