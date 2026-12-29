//! Display observations only. Never use a preview to execute an edit or classify risk.
const std = @import("std");
const clean = @import("display_text.zig");

/// A pair of short, whole lines from a committed edit. Empty means that side
/// of the change is absent. Never cut a credential or a code point in half.
pub const Edit = struct {
    const Line = struct {
        bytes: [160]u8 = undefined,
        len: u8 = 0,

        pub fn slice(self: *const Line) []const u8 {
            return self.bytes[0..self.len];
        }

        fn from(raw: []const u8) ?Line {
            var line: Line = .{};
            if (raw.len > line.bytes.len or !std.unicode.utf8ValidateSlice(raw)) return null;
            var i: usize = 0;
            while (i < raw.len) {
                const rune = clean.decode(raw, i);
                if (rune.cp == '\n' or clean.displayCodepoint(rune.cp) != rune.cp) return null;
                i = rune.end;
            }
            @memcpy(line.bytes[0..raw.len], raw);
            line.len = @intCast(raw.len);
            return line;
        }
    };

    before: Line,
    after: Line,

    pub fn init(before: []const u8, after: []const u8) ?Edit {
        const old = Line.from(before) orelse return null;
        const new = Line.from(after) orelse return null;
        if (std.mem.eql(u8, before, after) or sensitive(before) or sensitive(after)) return null;
        return .{ .before = old, .after = new };
    }

    pub fn sensitive(raw: []const u8) bool {
        for ([_][]const u8{
            "authorization", "bearer ", "cookie", "password",    "passwd",      "secret",     "token", "credential",
            "api_key",       "api-key", "apikey", "private key", "private_key", "-----begin", "sk-",   "ghp_",
            "github_pat_",   "xoxb-",   "AKIA",   "access_key",  "accesskey",   "passphrase", "://",
        }) |marker| if (std.ascii.findIgnoreCase(raw, marker) != null) return true;
        // Opaque values can appear without their key, e.g. in a config array.
        var run: usize = 0;
        for (raw) |c| {
            run = if (std.ascii.isAlphanumeric(c) or c == '+' or c == '/' or c == '_' or c == '-') run + 1 else 0;
            if (run >= 32) return true;
        }
        return false;
    }

    /// Only inspect the replacement supplied by the caller, never surrounding
    /// file contents. Drop shared context on both ends, including for inserts.
    pub fn firstChange(before: []const u8, after: []const u8) ?Edit {
        if (before.len > 64 * 1024 or after.len > 64 * 1024) return null;
        var old = before;
        var new = after;
        while (old.len != 0 and new.len != 0) {
            const a = std.mem.sliceTo(old, '\n');
            const b = std.mem.sliceTo(new, '\n');
            if (!std.mem.eql(u8, a, b)) break;
            old = old[@min(a.len + 1, old.len)..];
            new = new[@min(b.len + 1, new.len)..];
        }
        while (old.len != 0 and new.len != 0) {
            const a = lastLine(old);
            const b = lastLine(new);
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, old[a..], "\r\n"), std.mem.trimEnd(u8, new[b..], "\r\n"))) break;
            old = old[0..a];
            new = new[0..b];
        }
        return init(std.mem.trimEnd(u8, std.mem.sliceTo(old, '\n'), "\r"), std.mem.trimEnd(u8, std.mem.sliceTo(new, '\n'), "\r"));
    }

    fn lastLine(s: []const u8) usize {
        const end = s.len - @as(usize, @intFromBool(s[s.len - 1] == '\n'));
        return if (std.mem.lastIndexOfScalar(u8, s[0..end], '\n')) |n| n + 1 else 0;
    }
};

/// Only count output rows for direct line-oriented searches. Count, context,
/// file-only, multiline, pipelines and shell expansions have different units.
pub fn searchLines(command: []const u8, stdout: []const u8) ?u64 {
    if (command.len > 4096 or std.mem.indexOfAny(u8, command, "\r\n;&|<>`$(){}#\\") != null) return null;
    var words = std.mem.tokenizeAny(u8, command, " \t");
    const exe = std.fs.path.basename(words.next() orelse return null);
    const rg = std.mem.eql(u8, exe, "rg");
    if (!rg and !std.mem.eql(u8, exe, "grep")) return null;
    while (words.next()) |word| {
        // Quoting a flag or expanding a glob can change the output format.
        const start = std.mem.trimStart(u8, word, "'\"");
        if (start.len != word.len and std.mem.startsWith(u8, start, "-")) return null;
        if (std.mem.indexOfAny(u8, word, "*?[") != null) return null;
        if (word[0] != '-') continue;
        const flags: []const u8 = if (rg) "niwFsSH" else "niwFsHErR";
        for (word[1..]) |ch| if (std.mem.indexOfScalar(u8, flags, ch) == null) return null;
    }
    if (std.ascii.findIgnoreCase(stdout, "binary file") != null) return null;
    return @import("line_stats.zig").count(stdout);
}
