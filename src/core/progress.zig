//! Host observations for the current user-facing stage. Never include tool
//! arguments, untrusted results or private reasoning in a generated report.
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

/// At most one stage of calls. Counts are operations, not distinct files.
pub const Stage = struct {
    chinese: bool = false,
    prior_calls: u32 = 0,
    reads: u8 = 0,
    writes: u8 = 0,
    commands: u8 = 0,
    other: u8 = 0,
    failed: u8 = 0,

    pub fn total(self: Stage) u16 {
        return @as(u16, self.reads) + self.writes + self.commands + self.other + self.failed;
    }

    /// Only infer transitions witnessed by the host. A command after
    /// edits may be a check or more work, so never call it a passed test.
    pub fn changesPhase(self: Stage, name: []const u8) bool {
        return switch (Kind.fromName(name)) {
            .write, .edit => self.writes == 0 and (self.reads != 0 or self.commands != 0),
            .bash => self.writes != 0,
            else => false,
        };
    }

    pub fn record(self: *Stage, name: []const u8, failed: bool) void {
        if (failed) {
            self.failed +|= 1;
            return;
        }
        switch (Kind.fromName(name)) {
            .read, .image => self.reads +|= 1,
            .write, .edit => self.writes +|= 1,
            .bash => self.commands +|= 1,
            else => self.other +|= 1,
        }
    }
};

/// A retry continues the same visible stage. Its own execution count and
/// timing still belong to the new run, independent of this display state.
pub const Tracker = struct {
    stage: Stage = .{},
    last_report: ?std.Io.Timestamp = null,

    pub fn due(self: Tracker, io: std.Io) bool {
        const count = self.stage.total();
        if (count == 0) return false;
        if (count >= interval) return true;
        const since = self.last_report orelse return false;
        return since.untilNow(io, .awake).toMilliseconds() >= elapsed_ms;
    }

    pub fn beforeTool(self: Tracker, io: std.Io, name: []const u8, explained: bool) ?Stage {
        if (self.last_report == null or self.due(io) or (!explained and self.stage.changesPhase(name))) return self.stage;
        return null;
    }

    pub fn reportedNow(self: *Tracker, io: std.Io) void {
        self.stage = .{ .chinese = self.stage.chinese, .prior_calls = self.stage.prior_calls +| self.stage.total() };
        self.last_report = std.Io.Clock.awake.now(io);
    }
};

pub fn usesChinese(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (c >= 0x3400 and c <= 0x9fff) return true;
    return false;
}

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
