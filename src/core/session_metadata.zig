const std = @import("std");

/// A small owned, single-line UTF-8 title. Empty means no title.
pub const Title = struct {
    buf: [256]u8 = @splat(0),
    len: u16 = 0,

    /// Explicit renames cannot silently truncate a title or accept control bytes.
    pub fn parse(input: []const u8) !Title {
        const trimmed = std.mem.trim(u8, input, " ");
        const view = std.unicode.Utf8View.init(trimmed) catch return error.InvalidTitle;
        var it = view.iterator();
        var count: usize = 0;
        while (it.nextCodepoint()) |cp| {
            count += 1;
            if (count > 64 or cp < 32 or @import("../util/display_text.zig").displayCodepoint(cp) != cp) return error.InvalidTitle;
        }
        const result = fromText(trimmed);
        if (result.len == 0) return error.InvalidTitle;
        return result;
    }

    pub fn fromText(input: []const u8) Title {
        var result: Title = .{};
        var iter = (std.unicode.Utf8View.init(input) catch return result).iterator();
        var pending_space = false;
        var count: usize = 0;
        while (iter.nextCodepointSlice()) |bytes| {
            const cp = std.unicode.utf8Decode(bytes) catch unreachable;
            if (cp <= 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0xa0 or cp == 0x1680 or
                (cp >= 0x2000 and cp <= 0x200a) or cp == 0x2028 or cp == 0x2029 or
                cp == 0x202f or cp == 0x205f or cp == 0x3000)
            {
                if (result.len != 0) pending_space = true;
                continue;
            }
            if (count == 64) break;
            if (pending_space) {
                if (count + 1 >= 64) break;
                result.buf[result.len] = ' ';
                result.len += 1;
                count += 1;
                pending_space = false;
            }
            @memcpy(result.buf[result.len..][0..bytes.len], bytes);
            result.len += @intCast(bytes.len);
            count += 1;
        }
        return result;
    }

    pub fn text(self: *const Title) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn eql(a: Title, b: Title) bool {
        return std.mem.eql(u8, a.text(), b.text());
    }
};

/// A picker-open observation, never written to the session checkpoint.
pub const Activity = enum {
    none,
    running,
    attached,
    running_attached,
    unknown,

    pub fn known(running: bool, attached: bool) Activity {
        return if (running) (if (attached) .running_attached else .running) else (if (attached) .attached else .none);
    }
};

pub const SavedSession = struct {
    id: [32]u8,
    modified_ms: i64,
    activity: Activity = .none,
    title: Title = .{},
    /// Owned canonical project for daemon rows; foreground rows are launcher-local.
    project: ?[]const u8 = null,
    /// Only the current project's disk scan can supply a row without an index entry.
    unindexed: bool = false,
};

pub fn freeSavedSessions(a: std.mem.Allocator, sessions: []SavedSession) void {
    for (sessions) |row| if (row.project) |project| a.free(project);
    a.free(sessions);
}
