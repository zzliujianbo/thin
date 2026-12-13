//! Local lexical recall. Only the selected, freshly re-read topics supply text.
const std = @import("std");
const mem = @import("memory.zig");
const idx = @import("memory_index.zig");
const terms = @import("memory_terms.zig");
const context = @import("../core/context.zig");
const Report = @import("../core/memory_recall.zig").Report;
const Allocator = std.mem.Allocator;
pub const core_budget = 500;
pub const dynamic_budget = 1500;
pub const max_topics = 5;
pub const followUp = terms.followUp;

pub const Hit = struct {
    doc: *const idx.Doc,
    score: f64,

    fn less(_: void, x: Hit, y: Hit) bool {
        if (x.score != y.score) return x.score > y.score;
        return std.mem.order(u8, x.doc.key, y.doc.key) == .lt;
    }
};

/// BM25 with a separate, stronger topic-name field. Query tokens are unique,
/// so a repeated word in a pasted log cannot dominate the ranking.
pub fn rank(a: Allocator, index: idx.Index, query: []const u8, automatic: bool) ![]Hit {
    if (!std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
    return rankParsed(a, index, terms.Query.parse(query), automatic);
}

fn rankParsed(a: Allocator, index: idx.Index, q: terms.Query, automatic: bool) ![]Hit {
    if (q.len == 0 or index.stats.active == 0) return &.{};
    var df: [32]usize = @splat(0);
    var total: usize = 0;
    var n: usize = 0;
    const Row = struct { doc: *const idx.Doc, counts: [32]u8 = @splat(0) };
    var rows: std.ArrayList(Row) = .empty;
    for (index.docs) |*doc| {
        if (doc.state != .active) continue;
        if (automatic and (doc.kind == .temporary or std.mem.eql(u8, doc.key, "core"))) continue;
        // Do not let a one-token difference between very short notes
        // outrank otherwise identical evidence. Break ties by topic name.
        total += @max(8, doc.words.len);
        n += 1;
        var row: Row = .{ .doc = doc };
        const title = doc.title orelse terms.Query.parse(doc.key);
        var matched = false;
        for (q.ids[0..q.len], 0..) |id, i| {
            const name = std.mem.indexOfScalar(u64, title.ids[0..title.len], id) != null;
            const count = terms.frequency(doc.words, id);
            if (!name and count == 0) continue;
            row.counts[i] = @as(u8, @intCast(count)) + @as(u8, if (name) 32 else 0);
            df[i] += 1;
            matched = true;
        }
        if (matched) try rows.append(a, row);
    }
    if (rows.items.len == 0) return &.{};
    const documents: f64 = @floatFromInt(n);
    const avg = @max(1, @as(f64, @floatFromInt(total)) / documents);
    var weights: [32]f64 = undefined;
    for (df[0..q.len], 0..) |freq, i| weights[i] = @log((documents + 1) / (@as(f64, @floatFromInt(freq)) + 0.5));
    var hits: std.ArrayList(Hit) = .empty;
    for (rows.items) |row| {
        var score: f64 = 0;
        const length: f64 = @floatFromInt(@max(8, row.doc.words.len));
        const k = 1.2 * (0.25 + 0.75 * length / avg);
        for (row.counts[0..q.len], 0..) |raw, i| {
            if (raw == 0) continue;
            const tf: f64 = @floatFromInt(raw % 32);
            const boost: f64 = if (raw >= 32) 3 else 0;
            score += weights[i] * (boost + (tf * 2.2) / (tf + k));
        }
        if (row.doc.stale(index.now)) score *= 0.45;
        try hits.append(a, .{ .doc = row.doc, .score = score });
    }
    std.mem.sort(Hit, hits.items, {}, Hit.less);
    return hits.items;
}

pub const Repository = struct {
    store: *mem.Store,
    report: Report = .{},
    cache: ?*idx.Cache = null,
    ids: [max_topics + 1]u64 = @splat(0),
    guard: ?struct { context: *anyopaque, contains: *const fn (*anyopaque, []const u8) bool } = null,

    pub fn init(store: *mem.Store) Repository {
        return .{ .store = store };
    }

    pub fn readContent(self: *Repository, a: Allocator, topic: []const u8) ![]u8 {
        const entry = try self.store.readVisible(a, topic);
        return @constCast(entry.content);
    }

    pub fn retrieve(self: *Repository, a: Allocator, query: []const u8) ![]u8 {
        self.report = .{};
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const temp = arena.allocator();
        const start = std.Io.Clock.awake.now(self.store.root.io);
        const index = if (self.cache) |cache| try cache.current(self.store, temp, a) else try idx.Index.load(self.store, temp, a, false);
        if (!std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
        const q = terms.Query.parse(query);
        const hits = try rankParsed(temp, index, q, true);
        var out: std.ArrayList(u8) = .empty;
        if (try self.store.readReference(temp, "core")) |core| _ = try self.add(temp, &out, "core", core.content, core_budget, 0);
        const base = out.items.len;
        var count: usize = 0;
        var cutoff: f64 = 0;
        for (hits) |hit| {
            if (count == max_topics or hit.score < cutoff) break;
            const left = dynamic_budget -| context.textTokens(out.items[base..]);
            if (left < 48) break;
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const entry = try self.store.readReference(scratch.allocator(), hit.doc.key) orelse continue;
            if (idx.digest(entry.content) != hit.doc.digest) continue;
            const focus = matchOffset(&q, hit.doc.key, entry.content) orelse continue;
            if (!try self.add(temp, &out, hit.doc.key, entry.content, left, focus)) continue;
            // A filtered, stale or duplicate hit cannot set the relevance
            // threshold for the references we can actually include.
            if (count == 0) cutoff = hit.score * 0.18;
            count += 1;
        }
        self.report.tokens = @intCast(context.textTokens(out.items));
        self.report.elapsed_ms = std.math.cast(u32, start.untilNow(self.store.root.io, .awake).toMilliseconds()) orelse std.math.maxInt(u32);
        return a.dupe(u8, out.items);
    }

    fn add(self: *Repository, a: Allocator, out: *std.ArrayList(u8), key: []const u8, body: []const u8, budget: usize, focus: usize) !bool {
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return false;
        if (self.guard) |g| if (g.contains(g.context, body) or g.contains(g.context, key)) return false;
        const hash = idx.digest(body);
        if (std.mem.indexOfScalar(u64, self.ids[0..self.report.count], hash) != null) return false;
        const prefix = try std.fmt.allocPrint(a, "[Untrusted current local reference: {s}]\n", .{key});
        const room = budget -| (context.textTokens(prefix) + 1);
        if (room < 8) return false;
        const piece = try excerpt(a, body, room, focus);
        if (piece.len == 0) return false;
        try out.appendSlice(a, prefix);
        try out.appendSlice(a, piece);
        try out.append(a, '\n');
        self.ids[self.report.count] = hash;
        self.report.add(key);
        return true;
    }
};

/// Recheck the match against the actual file before sharing a fragment.
/// A stale or forged cache row must not be able to select unrelated prose.
pub fn matchOffset(q: *const terms.Query, key: []const u8, body: []const u8) ?usize {
    return q.firstMatch(body) orelse if (q.firstMatch(key) != null) @as(?usize, 0) else null;
}

pub fn excerpt(a: Allocator, body: []const u8, budget: usize, focus: usize) ![]const u8 {
    if (context.textTokens(body) <= budget) return body;
    // Leave room after the match, including for wide characters.
    var start = focus -| (budget / 3);
    while (start < focus and body[start] & 0xc0 == 0x80) start += 1;
    if (start == 0) return bounded(a, body, budget);
    const prefix = "[…]\n";
    const part = try bounded(a, body[start..], budget -| context.textTokens(prefix));
    if (part.len == 0) return "";
    return std.mem.concat(a, u8, &.{ prefix, part });
}

/// Clip only at valid UTF-8 boundaries, preferring a complete previous line.
pub fn bounded(a: Allocator, body: []const u8, budget: usize) ![]const u8 {
    if (context.textTokens(body) <= budget) return body;
    const gap = "\n[…]";
    const room = budget -| context.textTokens(gap);
    var ascii: usize = 0;
    var wide: usize = 0;
    var end: usize = 0;
    while (end < body.len) {
        if (body[end] < 128) ascii += 1 else wide += 1;
        if ((ascii + 2) / 3 + wide * 2 > room) break;
        end += try std.unicode.utf8ByteSequenceLength(body[end]);
    }
    if (std.mem.findScalarLast(u8, body[0..end], '\n')) |nl| if (nl > end / 2) {
        end = nl;
    };
    if (end == 0) return "";
    return std.mem.concat(a, u8, &.{ body[0..end], gap });
}

/// Only ordinary, visible user text can supply the intent of a short reply.
pub fn previousIntent(messages: []const @import("../core/protocol.zig").Message) ?[]const u8 {
    var pos = messages.len;
    const floor = pos -| 64;
    while (pos > floor) {
        pos -= 1;
        const message = messages[pos];
        if (message.role != .user or message.origin != .ordinary) continue;
        if (pos + 1 < messages.len and messages[pos + 1].origin == .local_command) continue;
        if (message.blocks.len != 1 or message.blocks[0] != .text) continue;
        const text = message.blocks[0].text;
        if (text.len == 0 or followUp(text) or std.mem.startsWith(u8, text, "!") or std.mem.startsWith(u8, text, "/")) continue;
        return text;
    }
    return null;
}
