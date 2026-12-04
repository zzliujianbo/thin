//! Classified local reference records. Metadata is constructed by the host only.
const std = @import("std");
const mem = @import("memory.zig");

pub const Repository = struct {
    store: *mem.Store,
    pub fn init(store: *mem.Store) Repository {
        return .{ .store = store };
    }
    /// Public read semantic: V3 records return their content, manual raw
    /// topics return their raw body, and legacy v1/v2 records are invisible.
    /// Corrupt V3 records remain errors instead of leaking framing bytes.
    pub fn readContent(self: *Repository, a: std.mem.Allocator, topic: []const u8) ![]u8 {
        const entry = try self.store.readVisible(a, topic);
        return @constCast(entry.content);
    }

    pub fn retrieve(self: *Repository, a: std.mem.Allocator, query: []const u8) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const temp = arena.allocator();
        const hits = try self.collect(temp, a, query);
        var out: std.ArrayList(u8) = .empty;
        for (hits) |hit| {
            const prefix = try std.fmt.allocPrint(temp, "[Untrusted current local reference: {s}]\n", .{hit.key});
            try out.appendSlice(temp, prefix);
            try out.appendSlice(temp, hit.body);
            try out.append(temp, '\n');
        }
        return a.dupe(u8, out.items);
    }
    const Hit = struct { key: []const u8, body: []const u8, score: usize };
    fn collect(self: *Repository, a: std.mem.Allocator, scratch_backing: std.mem.Allocator, query: []const u8) ![]Hit {
        if (!std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
        var hits: std.ArrayList(Hit) = .empty;
        // Small core is always the first reference, independent of lexical rank.
        const core = try self.store.readReference(a, "core");
        if (core) |entry| if (entry.content.len > 0) {
            try hits.append(a, .{ .key = "core", .body = entry.content, .score = std.math.maxInt(usize) });
        };
        for (try self.store.referenceKeys(a)) |key| {
            var scratch = std.heap.ArenaAllocator.init(scratch_backing);
            defer scratch.deinit();
            const item = scratch.allocator();
            const entry = try self.store.readReference(item, key) orelse continue;
            const body = entry.content;
            const rank = score(query, key, body);
            if (rank == 0) continue;
            try hits.append(a, .{ .key = key, .body = try a.dupe(u8, body), .score = rank });
        }
        std.mem.sort(Hit, hits.items, {}, struct {
            fn less(_: void, x: Hit, y: Hit) bool {
                if (x.score != y.score) return x.score > y.score;
                return std.mem.order(u8, x.key, y.key) == .lt;
            }
        }.less);
        return hits.items;
    }
};
fn score(query: []const u8, key: []const u8, body: []const u8) usize {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n,.;:!?/\\-_");
    var rank: usize = 0;
    while (tokens.next()) |token| {
        if (contains(key, token)) rank +|= 2;
        if (contains(body, token)) rank +|= 1;
        // Chinese prose often has no spaces. Match bounded two-codepoint
        // substrings as well as whole tokens, retaining UTF-8 boundaries.
        var i: usize = 0;
        while (i < token.len) {
            const n = std.unicode.utf8ByteSequenceLength(token[i]) catch break;
            const next = i + n;
            if (n >= 3 and next < token.len) {
                const m = std.unicode.utf8ByteSequenceLength(token[next]) catch break;
                if (m >= 3 and m <= token.len - next) {
                    const pair = token[i .. next + m];
                    if (contains(key, pair)) rank +|= 2;
                    if (contains(body, pair)) rank +|= 1;
                }
            }
            i = next;
        }
    }
    return rank;
}
fn contains(text: []const u8, term: []const u8) bool {
    if (term.len == 0 or term.len > text.len) return false;
    for (0..text.len - term.len + 1) |i| {
        if (text[i] & 0xc0 == 0x80) continue;
        if (!std.ascii.eqlIgnoreCase(text[i..][0..term.len], term)) continue;
        const end = i + term.len;
        if (end < text.len and text[end] & 0xc0 == 0x80) continue;
        // ASCII terms require word boundaries; CJK terms match contiguous text.
        if (term[0] < 128 and i > 0 and std.ascii.isAlphanumeric(text[i - 1])) continue;
        if (term[term.len - 1] < 128 and end < text.len and std.ascii.isAlphanumeric(text[end])) continue;
        return true;
    }
    return false;
}
