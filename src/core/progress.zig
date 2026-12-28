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

/// One factual cue per group. Higher priority failures take precedence.
/// Never copy commands, paths or untrusted output into a context message.
pub const Recovery = enum {
    none,
    failed,
    rejected,
    batch,
    timeout,
    denied,

    pub fn text(self: Recovery) ?[]const u8 {
        return switch (self) {
            .none => null,
            .failed => "A shell call failed. Check the exit status and diagnostics, including whether a search simply found no matches. Check for partial effects before retrying.",
            .rejected => "A shell call was rejected before execution. Check the reported reason and tool requirements. Respect approval boundaries.",
            .batch => "A shell batch had failures. Inspect individual results and reuse successful work. Reconsider only the failed items after checking for partial effects.",
            .timeout => "A shell command timed out. Check for partial effects and completed batch items before deciding whether a narrower check or a longer timeout is justified.",
            .denied => "Shell approval was denied. Respect the decision. Do not retry or work around it. Report any resulting blocker.",
        };
    }
};

/// A digest of the complete foreground batch distinguishes retries from
/// independent calls sent together. No arguments or output are retained.
pub const Batch = struct {
    fingerprint: ?u64 = null,
    skip: bool = false,
    recovery: Recovery = .none,

    pub fn noteFailure(self: *Batch, recovery: Recovery) void {
        if (@backingInt(recovery) > @backingInt(self.recovery)) self.recovery = recovery;
    }

    pub fn add(self: *Batch, call: @import("protocol.zig").ToolCall, key: ?u64, output: []const u8, failed: bool) void {
        switch (Kind.fromName(call.name)) {
            .background, .other => self.skip = true,
            else => {},
        }
        var digest = std.hash.Wyhash.hash(self.fingerprint orelse 0, call.name);
        digest = if (key) |k| std.hash.Wyhash.hash(digest, std.mem.asBytes(&k)) else std.hash.Wyhash.hash(digest, call.arguments);
        self.fingerprint = std.hash.Wyhash.hash(digest ^ @as(u64, @intFromBool(failed)), output);
    }
};

pub fn changedFile(file: ?@import("../util/line_stats.zig").File) bool {
    if (file) |stats| if (stats.changes) |delta| {
        return delta.added != 0 or delta.removed != 0 or delta.modified != 0;
    };
    return true;
}

pub const Work = struct {
    previous: ?u64 = null,
    repeats: u8 = 0,
    warned: bool = false,
    recovery: Recovery = .none,
    recovery_sent: bool = false,
    edited: bool = false,
    verification: enum { none, needed, failed } = .none,
    successful_check: bool = false,
    steered: bool = false,
    memory_handled: bool = false,

    pub fn finishBatch(self: *Work, batch: Batch) void {
        if (self.recovery != batch.recovery) {
            self.recovery = batch.recovery;
            self.recovery_sent = false;
        }
        const fingerprint = if (batch.skip) null else batch.fingerprint;
        if (fingerprint == null or self.previous != fingerprint) {
            self.previous = fingerprint;
            self.repeats = 0;
            self.warned = false;
        }
        if (fingerprint != null) self.repeats +|= 1;
    }

    pub fn recoveryCue(self: Work) ?[]const u8 {
        if (self.recovery_sent or (self.recovery == .failed and self.verification == .failed)) return null;
        return self.recovery.text();
    }

    pub fn changed(self: *Work, file: ?@import("../util/line_stats.zig").File) void {
        if (!changedFile(file)) return;
        if (!self.edited or self.successful_check) self.verification = .needed;
        self.edited = true;
        self.successful_check = false;
    }

    pub fn checked(self: *Work, passed: bool) void {
        if (!self.edited) return;
        self.successful_check = passed;
        self.verification = if (passed) .none else .failed;
    }

    pub fn repeated(self: Work) bool {
        return self.repeats >= 3 and !self.warned;
    }

    pub fn memoryDue(self: Work) bool {
        return !self.memory_handled and self.edited and (self.steered or self.successful_check);
    }
};
