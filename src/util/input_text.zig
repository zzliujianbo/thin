//! Shared input classification for command dispatch, queueing and recall.
const std = @import("std");
const text = @import("display_text.zig");

/// Unicode whitespace separates tokens even where command syntax only accepts ASCII.
pub fn commandStart(raw: []const u8) []const u8 {
    var i: usize = 0;
    while (i < raw.len) {
        const rune = text.decode(raw, i);
        if (!text.isWhitespace(rune.cp)) break;
        i = rune.end;
    }
    return raw[i..];
}

/// A second slash inside the first token identifies a path like /Users/demo.
/// A slash in a separate argument, as in /cd /Users/demo, leaves the command intact.
pub fn slashName(raw: []const u8) ?[]const u8 {
    const draft = commandStart(raw);
    if (draft.len == 0 or draft[0] != '/') return null;
    var end: usize = 1;
    while (end < draft.len) {
        const rune = text.decode(draft, end);
        if (text.isWhitespace(rune.cp)) break;
        if (rune.cp == '/' and end > 1) return null;
        end = rune.end;
    }
    return draft[0..end];
}

pub fn historyPrompt(raw: []const u8) bool {
    return std.mem.trimStart(u8, raw, " \t\r\n").len != 0 and slashName(raw) == null;
}
