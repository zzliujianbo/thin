//! Candidate-only saved-session picker. All data is owned by the caller.
const std = @import("std");
const session = @import("session_client.zig");
const metadata = @import("../core/session_metadata.zig");
const presentation = @import("presentation.zig");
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

pub const Rows = struct { lines: []const []const u8 = &.{}, selected_line: ?usize = null, can_confirm: bool = false };
pub fn rows(a: std.mem.Allocator, picker: *const Picker, columns: usize, max_rows: usize, current_project: ?[]const u8) !Rows {
    const count = @min(picker.itemCount(), @min(max_rows, 10));
    if (count == 0) return .{};
    const selected = @min(picker.selected, picker.itemCount() - 1);
    const start = @min(selected -| (count / 2), picker.itemCount() - count);
    const lines = try a.alloc([]const u8, count);
    var can_confirm = false;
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
        const label = if (title.len != 0) title else item.id[0..8];
        var stamp_buffer: [17]u8 = undefined;
        const stamp = savedTime(&stamp_buffer, item.modified_ms);
        const marker: []const u8 = if (start + index == selected) "> " else "  ";
        const room = columns -| marker.len;
        const raw = if (item.project orelse current_project) |project| blk: {
            const leaf = std.fs.path.basename(project);
            const folder = try presentation.singleLine(a, if (leaf.len == 0) project else leaf, (room -| 2) / 2);
            // Reserve space for the folder, but keep the title first on tiny screens.
            const label_room = if (room >= 6) room - 2 - text.width(folder) else room;
            const visible = label[0..text.fitBytes(label, label_room)];
            break :blk try std.fmt.allocPrint(a, "{s}{s}  {s}  {s}", .{ marker, visible, folder, stamp });
        } else try std.fmt.allocPrint(a, "{s}{s}  {s}", .{ marker, label, stamp });
        const fitted = text.fitBytes(raw, columns);
        lines[index] = raw[0..fitted];
        if (start + index == selected and columns >= 2) {
            const label_end = text.fitBytes(label, columns - 2);
            can_confirm = text.width(label[0..label_end]) != 0;
        }
    }
    return .{ .lines = lines, .selected_line = selected - start, .can_confirm = can_confirm };
}
