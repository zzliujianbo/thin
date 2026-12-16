//! Track when to request an optional progress update.
const std = @import("std");

pub const interval = 5;
pub const elapsed_ms = 60_000;

pub const Kind = enum {
    memory,
    bash,
    read,
    write,
    edit,
    image,
    background,
    other,
    pub fn fromName(name: []const u8) Kind {
        if (std.mem.eql(u8, name, "memory")) return .memory;
        if (std.mem.eql(u8, name, "bash")) return .bash;
        if (std.mem.eql(u8, name, "read_file")) return .read;
        if (std.mem.eql(u8, name, "write_file")) return .write;
        if (std.mem.eql(u8, name, "edit_file")) return .edit;
        if (std.mem.eql(u8, name, "read_image")) return .image;
        if (std.mem.eql(u8, name, "background")) return .background;
        return .other;
    }
};

/// Retained for v7 checkpoints and older events on the same wire protocol.
pub const Stage = struct {
    chinese: bool = false,
    prior_calls: u32 = 0,
    reads: u8 = 0,
    writes: u8 = 0,
    commands: u8 = 0,
    other: u8 = 0,
    failed: u8 = 0,
};

/// A retry continues the same review interval. Start the clock at the first
/// actual tool start so a long first command counts even without opening prose.
pub const Tracker = struct {
    calls: u8 = 0,
    since: ?std.Io.Timestamp = null,

    pub fn started(self: *Tracker, now: std.Io.Timestamp) void {
        if (self.since == null) self.since = now;
        self.calls +|= 1;
    }

    pub fn due(self: Tracker, io: std.Io) bool {
        if (self.calls == 0) return false;
        if (self.calls >= interval) return true;
        const since = self.since orelse return false;
        return since.untilNow(io, .awake).toMilliseconds() >= elapsed_ms;
    }

    pub fn reset(self: *Tracker, io: std.Io) void {
        self.* = .{ .since = std.Io.Clock.awake.now(io) };
    }
};

/// Count visible prose across split blocks. Ignore whitespace, punctuation
/// and short acknowledgements. Tool arguments and reasoning never qualify.
pub fn hasProse(blocks: []const @import("protocol.zig").Block) bool {
    var letters: usize = 0;
    for (blocks) |block| {
        if (block != .text) continue;
        const view = std.unicode.Utf8View.init(block.text) catch continue;
        var it = view.iterator();
        while (it.nextCodepoint()) |c| {
            if (c < 128) {
                if (!std.ascii.isAlphanumeric(@intCast(c))) continue;
            } else if (c == 0xa0 or (c >= 0x2000 and c <= 0x206f) or
                (c >= 0x3000 and c <= 0x303f) or (c >= 0xff01 and c <= 0xff65)) continue;
            letters += 1;
            if (letters >= 4) return true;
        }
    }
    return false;
}
