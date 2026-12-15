//! Session-local submitted user inputs, independent of clipped display records.
//! No disk persistence. Only /q can add a slash command to editor recall.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const History = struct {
    entries: std.ArrayList([]u8) = .empty,
    bytes: usize = 0,
    index: ?usize = null,

    /// Keep long-running sessions bounded without making the cap visible as a
    /// navigation error. Oldest entries are evicted first.
    const max_entries: usize = 256;
    const max_bytes: usize = 2 * 1024 * 1024;
    // The editor still shows a copy of an evicted entry. Keep the draft
    // parked and let Down move to the first entry that is still available.
    const before_oldest = std.math.maxInt(usize);
    const quick_prefix = "/q ";

    pub fn deinit(self: *History, a: Allocator) void {
        for (self.entries.items) |entry| release(a, entry);
        self.entries.deinit(a);
        self.* = .{};
    }

    fn release(a: Allocator, entry: []u8) void {
        std.crypto.secureZero(u8, entry);
        a.free(entry);
    }

    /// Perform every fallible allocation before launching a task. Capacity may
    /// grow, but failure changes neither entries nor the navigation selection.
    pub fn prepare(self: *History, a: Allocator, value: []const u8) ![]u8 {
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidHistoryInput;
        const owned = try a.dupe(u8, value);
        errdefer release(a, owned);
        try self.entries.ensureUnusedCapacity(a, 1);
        return owned;
    }

    pub fn discard(a: Allocator, prepared: []u8) void {
        release(a, prepared);
    }

    /// Called only after the task successfully starts. Infallible ownership transfer.
    pub fn commit(self: *History, a: Allocator, prepared: []u8) void {
        self.index = null;
        self.insertOwned(a, self.entries.items.len, prepared);
    }

    /// A quick reply can arrive while a normal submit owns a reserved slot
    /// or the user is already browsing older inputs. Preserve both.
    pub fn rememberQuick(self: *History, a: Allocator, question: []const u8) !void {
        try self.entries.ensureUnusedCapacity(a, 2);
        const entry = try std.mem.concat(a, u8, &.{ quick_prefix, question });
        self.insertOwned(a, self.entries.items.len, entry);
    }

    /// A same-session replay can replace ordinary prompts, but it cannot
    /// restore local quick questions. A session switch still calls deinit.
    pub fn resetForReplay(self: *History, a: Allocator) void {
        self.index = null;
        var kept: usize = 0;
        for (self.entries.items) |entry| {
            if (std.mem.startsWith(u8, entry, quick_prefix)) {
                self.entries.items[kept] = entry;
                kept += 1;
            } else {
                self.bytes -= entry.len;
                release(a, entry);
            }
        }
        self.entries.items.len = kept;
    }

    /// The snapshot predates questions asked while it was in flight.
    pub fn commitReplay(self: *History, a: Allocator, prepared: []u8) void {
        var at = self.entries.items.len;
        while (at > 0 and std.mem.startsWith(u8, self.entries.items[at - 1], quick_prefix)) at -= 1;
        self.insertOwned(a, at, prepared);
    }

    fn insertOwned(self: *History, a: Allocator, at: usize, prepared: []u8) void {
        self.entries.insertAssumeCapacity(at, prepared);
        if (self.index) |i| {
            if (i != before_oldest and i >= at) self.index = i + 1;
        }
        self.bytes +|= prepared.len;
        while (self.entries.items.len > max_entries or self.bytes > max_bytes) {
            const oldest = self.entries.orderedRemove(0);
            self.bytes -|= oldest.len;
            if (self.index) |index| {
                self.index = if (index == 0 or index == before_oldest) before_oldest else index - 1;
            }
            release(a, oldest);
        }
    }

    pub const Selection = struct { index: ?usize, text: []const u8 };
    /// Pure lookup. The UI publishes index only after editor allocation succeeds.
    pub fn target(self: *const History, forward: bool) ?Selection {
        if (self.entries.items.len == 0) return null;
        if (self.index == before_oldest)
            return if (forward) .{ .index = 0, .text = self.entries.items[0] } else null;
        const index = if (forward) blk: {
            const current = self.index orelse return null;
            if (current + 1 == self.entries.items.len) return .{ .index = null, .text = "" };
            break :blk current + 1;
        } else if (self.index) |current| current -| 1 else self.entries.items.len - 1;
        return .{ .index = index, .text = self.entries.items[index] };
    }
};
