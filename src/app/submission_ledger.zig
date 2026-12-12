//! Bounded accepted and rejected submission receipts. No prompt text is retained.
const std = @import("std");
const protocol = @import("../daemon/protocol.zig");

pub const Receipt = struct {
    request: u64 = 0,
    kind: protocol.TaskKind = .prompt,
    /// SHA-256 over kind and exact text; a reused nonce with other content is
    /// rejected rather than being answered as "already accepted".
    digest: [32]u8 = @splat(0),
    accepted: bool = false,
    task: u64 = 0,

    pub fn matches(self: Receipt, kind: protocol.TaskKind, digest: [32]u8) bool {
        return self.kind == kind and std.mem.eql(u8, &self.digest, &digest);
    }
};

pub fn submitDigest(kind: protocol.TaskKind, text: []const u8) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(@tagName(kind));
    hash.update(&[_]u8{0});
    hash.update(text);
    return hash.finalResult();
}

/// Owned by one session. Querying an expired nonce never implies rejection.
pub const Ledger = struct {
    receipts: [16]Receipt = @splat(.{}),
    receipt_next: usize = 0,

    pub fn find(self: *const Ledger, id: u64) ?Receipt {
        for (self.receipts) |entry| if (entry.request == id and entry.request != 0) return entry;
        return null;
    }

    pub fn record(self: *Ledger, id: u64, kind: protocol.TaskKind, digest: [32]u8, accepted: bool, task_id: u64) void {
        self.receipts[self.receipt_next] = .{ .request = id, .kind = kind, .digest = digest, .accepted = accepted, .task = task_id };
        self.receipt_next = (self.receipt_next + 1) % self.receipts.len;
    }
};
