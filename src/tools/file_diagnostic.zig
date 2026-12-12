//! The only fields a file-operation failure may carry into history and captions.
const std = @import("std");
const clean = @import("../util/display_text.zig");

pub const Operation = enum { open, read, edit, write };
pub const Envelope = struct {
    @"error": []const u8,
    operation: Operation,
    path: []const u8,
    edit_index: ?usize = null,
    match_count: ?usize = null,
    match_lines: ?[]const usize = null,
};
/// One starting line per occurrence, including repeats on the same line.
pub const max_match_lines = 8;
pub const max_path_bytes = 256;
// Includes worst-case quotes/backslashes, the error name and bounded edit facts.
pub const max_wire_bytes = 1024;

pub fn safePath(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const safe = try clean.sanitizePrefix(a, raw, max_path_bytes);
    errdefer a.free(safe.text);
    for (safe.text) |*byte| if (byte.* == '\n' or byte.* == '\t') {
        byte.* = ' ';
    };
    if (!safe.truncated) return safe.text;
    const marked = try std.mem.concat(a, u8, &.{ safe.text, "…" });
    a.free(safe.text);
    return marked;
}

pub fn isErrorName(text: []const u8) bool {
    if (text.len == 0 or text.len > 128 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[1..]) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}
