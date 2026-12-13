//! One tokenizer for queries and indexed documents. No query text is stored.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Query = struct {
    ids: [32]u64 = undefined,
    len: usize = 0,

    pub fn firstMatch(self: *const Query, text: []const u8) ?usize {
        var it = Iterator{ .text = text };
        while (it.next()) |id| {
            if (std.mem.indexOfScalar(u64, self.ids[0..self.len], id) != null) return it.token_start;
        }
        return null;
    }

    pub fn parse(text: []const u8) Query {
        var result: Query = .{};
        var it = Iterator{ .text = text };
        while (it.next()) |id| {
            if (std.mem.indexOfScalar(u64, result.ids[0..result.len], id) != null) continue;
            result.ids[result.len] = id;
            result.len += 1;
            if (result.len == result.ids.len) break;
        }
        return result;
    }
};

pub fn followUp(text: []const u8) bool {
    var clean = std.mem.trim(u8, text, " \t\r\n.!?");
    if (clean.len > 64) return false;
    while (std.mem.endsWith(u8, clean, "。") or std.mem.endsWith(u8, clean, "！") or std.mem.endsWith(u8, clean, "？"))
        clean = std.mem.trimEnd(u8, clean[0 .. clean.len - 3], " ");
    for ([_][]const u8{ "继续", "好的", "可以", "好", "那继续", "那你继续", "继续优化", "继续优化一下", "按你建议优化", "可以，按你建议优化", "同意", "接着做", "go ahead", "continue", "yes", "ok", "please continue" }) |word| {
        if (std.ascii.eqlIgnoreCase(clean, word)) return true;
    }
    return false;
}

fn hash(s: []const u8) ?u64 {
    if (s.len < 2) return null;
    for ([_][]const u8{ "继续", "可以", "好的", "一下", "什么", "怎么", "这个", "我们", "是否", "目前", "帮我", "有什", "的问", "了吗", "问题", "the", "and", "to", "of", "is", "in", "for", "it", "this", "that", "please", "with", "from", "on", "an", "as", "at", "do", "be", "you", "can" }) |stop| {
        if (std.ascii.eqlIgnoreCase(s, stop)) return null;
    }
    var h: u64 = 14695981039346656037;
    for (s) |c| h = (h ^ std.ascii.toLower(c)) *% 1099511628211;
    return h;
}

fn ideograph(cp: u21) bool {
    return (cp >= 0x3400 and cp <= 0x9fff) or (cp >= 0x3040 and cp <= 0x30ff) or
        (cp >= 0xac00 and cp <= 0xd7af) or (cp >= 0x20000 and cp <= 0x323af);
}

const Iterator = struct {
    text: []const u8,
    pos: usize = 0,
    previous: ?usize = null,
    // Preserve a dotted filename or snake_case identifier as well as its parts.
    whole_end: usize = 0,
    token_start: usize = 0,

    fn next(self: *Iterator) ?u64 {
        const s = self.text;
        while (self.pos < s.len) {
            const start = self.pos;
            self.token_start = start;
            if (std.ascii.isAlphanumeric(s[start])) {
                self.previous = null;
                if (start >= self.whole_end) {
                    var end = start;
                    while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_' or s[end] == '.' or s[end] == '-')) end += 1;
                    self.whole_end = end;
                    const whole = std.mem.trimEnd(u8, s[start..end], "._-");
                    if (std.mem.findAny(u8, whole, "._-") != null) if (hash(whole)) |id| return id;
                }
                while (self.pos < s.len and std.ascii.isAlphanumeric(s[self.pos])) self.pos += 1;
                if (hash(s[start..self.pos])) |id| return id;
                continue;
            }
            const n = std.unicode.utf8ByteSequenceLength(s[start]) catch return null;
            if (n > s.len - start) return null;
            self.pos += n;
            const cp = std.unicode.utf8Decode(s[start..self.pos]) catch return null;
            if (!ideograph(cp)) {
                self.previous = null;
                continue;
            }
            const previous = self.previous;
            self.previous = start;
            if (previous) |first| {
                self.token_start = first;
                if (hash(s[first..self.pos])) |id| return id;
            } else if (self.pos == s.len or s[self.pos] < 128) {
                if (hash(s[start..self.pos])) |id| return id;
            }
        }
        return null;
    }
};

pub fn terms(a: Allocator, text: []const u8) ![]const u64 {
    var result: std.ArrayList(u64) = .empty;
    var it = Iterator{ .text = text };
    while (it.next()) |id| {
        try result.append(a, id);
        if (result.items.len == 32768) break;
    }
    std.mem.sort(u64, result.items, {}, std.sort.asc(u64));
    return result.toOwnedSlice(a);
}

pub fn frequency(sorted: []const u64, term: u64) usize {
    var low: usize = 0;
    var high = sorted.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (sorted[mid] < term) low = mid + 1 else high = mid;
    }
    var stop = low;
    while (stop < sorted.len and sorted[stop] == term and stop - low < 16) stop += 1;
    return stop - low;
}
