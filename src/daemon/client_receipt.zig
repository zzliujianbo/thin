//! Unconfirmed request identity is local to the frontend and bound to one session.
const std = @import("std");
const ids = @import("../app/session_id.zig");
const session_client = @import("../ui/session_client.zig");

pub const Receipt = struct {
    /// Cryptographically random, non-zero. The owner dedups submissions by
    /// this value alone, so it must never be derived from a per-frontend
    /// counter: two fresh frontends would otherwise mint the same receipt.
    req: u64,
    kind: session_client.TaskKind,
    digest: [32]u8,
    /// Session identity this receipt belongs to. A retry may only reuse the
    /// nonce inside the same session; a different session mints a new one.
    session: ?ids.Id,
};

/// A fresh logical submission gets an unpredictable receipt nonce. The RPC
/// envelope id stays sequential; only this dedup token is random. Kernel
/// randomness, never wall-clock or pid, so two frontends cannot collide.
pub fn allocReceiptId(io: std.Io) !u64 {
    while (true) {
        var bytes: [8]u8 = undefined;
        try io.randomSecure(&bytes);
        const value = std.mem.readInt(u64, &bytes, .little);
        // The owner reserves 0 as "no receipt".
        if (value != 0) return value;
    }
}

/// Only an unconfirmed receipt from the same session with the same kind and
/// digest may supply the nonce for an explicit retry.
pub fn reusableReceipt(receipt: ?Receipt, session: ?ids.Id, kind: session_client.TaskKind, digest: *const [32]u8) ?Receipt {
    const known = receipt orelse return null;
    const bound = known.session orelse return null;
    const current = session orelse return null;
    if (known.kind != kind) return null;
    if (!std.mem.eql(u8, &known.digest, digest)) return null;
    if (!std.mem.eql(u8, &bound, &current)) return null;
    return known;
}

/// Canonical digest of one logical submission (kind + exact text).
pub fn submissionDigest(kind: session_client.TaskKind, text: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&[_]u8{@backingInt(kind)});
    hasher.update(text);
    hasher.final(&digest);
    return digest;
}

/// Owner answer for one unconfirmed receipt (side-effect free).
pub const ReceiptQuery = union(enum) { accepted: u64, rejected, unknown };
