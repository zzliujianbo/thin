//! History, undisplayed live events and drafts have distinct retention rules.
const std = @import("std");

/// One encoded display event with its stream position.
const Entry = struct {
    seq: u64,
    json: []u8,
    batch_row: bool = false,
};

/// First index whose sequence is greater than `since`; entries are sorted by seq.
pub fn firstSeqAfter(items: []const Entry, since: u64) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].seq <= since) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// History storage for already-encoded events. Owns each JSON buffer.
pub const Ring = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Ring) void {
        for (self.items.items) |entry| self.allocator.free(entry.json);
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn push(self: *Ring, seq: u64, json: []u8) !void {
        // firstSeqAfter relies on strict ordering; the caller retains ownership
        // unless append succeeds.
        if (self.items.items.len != 0 and seq <= self.items.items[self.items.items.len - 1].seq) return error.InvalidSequence;
        try self.items.append(self.allocator, .{ .seq = seq, .json = json });
    }

    pub fn oldestSeq(self: *const Ring) ?u64 {
        if (self.items.items.len == 0) return null;
        return self.items.items[0].seq;
    }

    pub fn newestSeq(self: *const Ring) ?u64 {
        if (self.items.items.len == 0) return null;
        return self.items.items[self.items.items.len - 1].seq;
    }
};

/// Live events are retained until acknowledged. Ownership transfers only on
/// successful push.
/// `reclaimed_through` is a stream watermark and may include positions that
/// were occupied by history-only rows rather than live entries.
pub const LiveRing = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Entry) = .empty,
    /// Contiguous retirement watermark: every position up to here is proven.
    reclaimed_through: u64 = 0,
    /// Highest position any proven range retired. It may be ahead of
    /// `reclaimed_through` while an earlier independently shown event is still
    /// unproven; the retained entries are exactly those holes.
    highest_acknowledged: u64 = 0,

    pub fn deinit(self: *LiveRing) void {
        for (self.items.items) |entry| self.allocator.free(entry.json);
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn oldestSeq(self: *const LiveRing) ?u64 {
        return if (self.items.items.len == 0) null else self.items.items[0].seq;
    }

    pub fn newestSeq(self: *const LiveRing) ?u64 {
        return if (self.items.items.len == 0) null else self.items.items[self.items.items.len - 1].seq;
    }

    pub fn contains(self: *const LiveRing, seq: u64) bool {
        for (self.items.items) |entry| {
            if (entry.seq == seq) return true;
            if (entry.seq > seq) break;
        }
        return false;
    }

    pub fn push(self: *LiveRing, seq: u64, json: []u8) !void {
        if (seq <= self.reclaimed_through or (self.items.items.len != 0 and seq <= self.items.items[self.items.items.len - 1].seq)) return error.InvalidSequence;
        try self.items.append(self.allocator, .{ .seq = seq, .json = json });
    }

    /// Validate controller authority and the published high watermark before
    /// reclamation. Older acknowledgements are harmless retransmissions.
    pub fn acknowledge(self: *LiveRing, active_epoch: u64, epoch: u64, through: u64, high: u64) !void {
        return self.acknowledgeRange(active_epoch, epoch, 0, through, high);
    }

    /// Selective full-display proof. `first == 0` is the prefix `[0, last]`;
    /// otherwise exactly the inclusive interval is retired. Only positions
    /// inside the proven interval are removed, so an earlier unshown event is
    /// never covered by a later one. Retained entries are the holes.
    pub fn acknowledgeRange(self: *LiveRing, active_epoch: u64, epoch: u64, first: u64, last: u64, high: u64) !void {
        if (epoch == 0 or epoch != active_epoch) return error.StaleControl;
        if (first != 0 and first > last) return error.InvalidInput;
        if (last > high) return error.InvalidSequence;
        if (last == 0) return;
        var retained: usize = 0;
        for (self.items.items, 0..) |entry, index| {
            const inside = if (first == 0) entry.seq <= last else entry.seq >= first and entry.seq <= last;
            if (inside) {
                self.allocator.free(entry.json);
            } else {
                if (retained != index) self.items.items[retained] = entry;
                retained += 1;
            }
        }
        self.items.items.len = retained;
        if (last > self.highest_acknowledged) self.highest_acknowledged = last;
        // Contiguous retirement may only advance up to the oldest retained
        // position; a remaining hole keeps the exact-recovery cursor below it.
        const oldest = self.oldestSeq();
        const contiguous = if (oldest) |seq| @min(self.highest_acknowledged, seq -| 1) else self.highest_acknowledged;
        if (contiguous > self.reclaimed_through) self.reclaimed_through = contiguous;
    }
};

/// One exact draft boundary: the cumulative text/reasoning length after the
/// event at `seq`. Marks belong only to the current uncommitted run.
pub const DraftMark = struct { seq: u64, text: usize, reasoning: usize };
pub const DraftCut = struct { text: usize, reasoning: usize };

/// Bounded streaming text accumulator for the in-progress assistant draft.
pub const Draft = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    pub fn reset(self: *Draft) void {
        self.buf.clearRetainingCapacity();
        self.truncated = false;
    }

    pub fn append(self: *Draft, bytes: []const u8) !void {
        self.buf.appendSlice(self.allocator, bytes) catch |err| {
            self.truncated = true;
            return err;
        };
    }

    pub fn deinit(self: *Draft) void {
        self.buf.deinit(self.allocator);
    }
};
