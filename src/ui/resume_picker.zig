//! Candidate-only saved-session picker. All data is owned by the caller.
const std = @import("std");
const session = @import("session_client.zig");
const metadata = @import("../core/session_metadata.zig");
const presentation = @import("presentation.zig");
const activity = @import("activity.zig");
const text = @import("text.zig");

const git_review = @import("git_review.zig");

// The two navigation lists share the same input owner and frame confirmation.
// Git rows and their project path live together until the picker closes.
pub const GitList = struct { arena: std.heap.ArenaAllocator, project: []const u8, commits: []const git_review.Commit };

pub const Picker = struct {
    sessions: []session.SavedSession = &.{},
    git: ?GitList = null,
    selected: usize = 0,
    generation: u64 = 1,
    epoch: u64,
    session_id: ?[32]u8,
    launcher: ?[]u8,

    pub fn deinit(self: *Picker, a: std.mem.Allocator) void {
        if (self.git) |*list| list.arena.deinit() else metadata.freeSavedSessions(a, self.sessions);
        if (self.launcher) |value| a.free(value);
    }
    fn itemCount(self: *const Picker) usize {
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

const Badge = struct { text: []const u8 = "", spinning: bool = false };

fn activityBadge(state: @FieldType(session.SavedSession, "activity"), label: []const u8, room: usize, now_ms: u64, buf: *[64]u8) Badge {
    const attached = "  Attached";
    switch (state) {
        .none => return .{},
        .unknown, .attached => {
            const mark = if (state == .unknown) "  Unknown" else attached;
            return .{ .text = if (badgeFits(label, room, mark)) mark else "" };
        },
        .running => {
            const mark = std.fmt.bufPrint(buf, "  {s} Running", .{activity.spinner(now_ms)}) catch unreachable;
            return if (badgeFits(label, room, mark)) .{ .text = mark, .spinning = true } else .{};
        },
        .running_attached => {
            // Shorten the combined mark before shortening the title. Every
            // form still conveys both facts; if even the shortest won't fit, omit it.
            for ([_][]const u8{ " Running · Attached", " Attached", " A" }, 0..) |suffix, i| {
                const mark = std.fmt.bufPrint(buf, "  {s}{s}", .{ activity.spinner(now_ms), suffix }) catch unreachable;
                if (if (i == 2) badgeFits(label, room, mark) else text.width(label) + text.width(mark) <= room)
                    return .{ .text = mark, .spinning = true };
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
    spinner_visible: bool = false,
    // Byte positions in the sanitized rows. A title may contain the same glyph.
    spinner_offsets: [row_limit]usize = @splat(0),
};
pub fn rows(a: std.mem.Allocator, picker: *const Picker, columns: usize, max_rows: usize, current_project: ?[]const u8, now_ms: u64) !Rows {
    const count = @min(picker.itemCount(), @min(max_rows, row_limit));
    if (count == 0) return .{};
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
    for (picker.sessions[start..][0..count], 0..) |item, index| {
        const title = item.title.text();
        // The painter sanitizes before clipping. Measure those same glyphs,
        // not zero-width format controls that become visible replacements.
        const safe = try text.sanitize(a, title, 4096);
        const label = if (text.hasVisibleGlyph(title) and text.hasVisibleGlyph(safe)) safe else item.id[0..8];
        var stamp_buffer: [17]u8 = undefined;
        const stamp = savedTime(&stamp_buffer, item.modified_ms);
        const marker: []const u8 = if (start + index == selected) "> " else "  ";
        const room = columns -| marker.len;
        var buf: [64]u8 = undefined;
        const badge = activityBadge(item.activity, label, room, now_ms, &buf);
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
        if (badge.spinning) {
            result.spinner_visible = true;
            result.spinner_offsets[index] = marker.len + visible.len + "  ".len;
        }
        const raw = if (folder) |name|
            try std.fmt.allocPrint(a, "{s}{s}{s}  {s}  {s}", .{ marker, visible, badge.text, name, stamp })
        else
            try std.fmt.allocPrint(a, "{s}{s}{s}  {s}", .{ marker, if (badge.text.len == 0) label else visible, badge.text, stamp });
        lines[index] = raw[0..text.fitBytes(raw, columns)];
        if (start + index == selected) result.can_confirm = text.hasVisibleGlyph(visible);
    }
    return result;
}
