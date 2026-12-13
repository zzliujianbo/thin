//! Deterministic, allocation-free scanner for the terminal Markdown whitelist.
//! All positions retained in State are absolute sanitized-source byte offsets.
const std = @import("std");
const Style = @import("markdown_writer.zig").Style;
const table_plan = @import("table_plan.zig");

pub const max_inline_bytes: usize = 2048;
// Per source line, excluding LF. A literal preview can include a header,
// separator and the incomplete first row.
pub const max_table_line_bytes = 2048;
pub const max_preview_bytes = @max(max_inline_bytes, 3 * max_table_line_bytes + 2);
const depth_limit = 8;
const Kind = enum { strong, italic, strike, link, inline_code };
const Frame = struct {
    kind: Kind = .italic,
    close: usize = 0,
    close_len: usize = 0,
    url_end: usize = 0,
    url: bool = false,
};
pub const State = struct {
    at_line_start: bool = true,
    // Display-only list context. `gap` resumes at the same source offset,
    // after the separator but before any bytes of the next item.
    list: enum { none, item, continuation_indent, gap } = .none,
    fence_indent: u2 = 0,
    fence: u8 = 0,
    fence_len: usize = 0,
    fence_header: bool = false,
    fence_run: bool = false,
    fence_closing: bool = false,
    fence_count: usize = 0,
    fence_spaces: bool = false,
    table: enum { none, header, separator } = .none, // Literal fallback palette.
    layout: table_plan.Plan = .{},
    layout_stage: table_plan.Kind = .header,
    // Pressure fallback only: verbatim until the LF ending this accepted span.
    literal_table_end: usize = 0,
    // Next formatted row and already displayed cells within that row. The
    // latter is needed only when the terminal shrinks mid-logical-line.
    layout_part: u16 = 0,
    layout_cell: u16 = 0,
    heading: bool = false,
    quote: bool = false,
    escaped: bool = false,
    literal_until: usize = 0,
    depth: u8 = 0,
    frames: [depth_limit]Frame = @splat(.{}),
};
pub const Token = struct {
    text: []const u8,
    start: usize,
    end: usize,
    style: Style,
    after: State,
    exact: bool = true,
};
pub const Step = union(enum) { token: Token, need_more, end };

fn style(s: State) Style {
    var out: Style = .{};
    if (s.fence != 0) out.tone = .code else if (s.heading) out.tone = .heading else if (s.quote) out.tone = .quote;
    // A newline checkpoint belongs to the next line; don't style the LF.
    if (!s.at_line_start) switch (s.table) {
        .none => {},
        .header => out.tone = .table_header,
        .separator => out.tone = .muted,
    };
    for (s.frames[0..s.depth]) |frame| switch (frame.kind) {
        .strong => out.bold = true,
        .italic => out.italic = true,
        .strike => out.strike = true,
        .inline_code => out.tone = .inline_code,
        .link => {
            out.tone = if (frame.url) .link_url else .link;
            out.underline = !frame.url;
        },
    };
    return out;
}
fn token(source: []const u8, base: usize, offset: usize, n: usize, s: State, visible: []const u8, exact: bool) Step {
    _ = source;
    return .{ .token = .{ .text = visible, .start = base + offset, .end = base + offset + n, .style = style(s), .after = s, .exact = exact } };
}
fn scalarLen(byte: u8) usize {
    return if (byte < 0x80) 1 else if (byte < 0xe0) 2 else if (byte < 0xf0) 3 else 4;
}
fn consume(source: []const u8, base: usize, offset: usize, s: State) Step {
    const n = scalarLen(source[offset]);
    return token(source, base, offset, n, s, source[offset .. offset + n], true);
}
fn boundary(source: []const u8, offset: usize, final: bool, parent_end: ?usize, base: usize) struct { end: usize, decisive: bool } {
    var end = offset;
    const cap = offset +| max_inline_bytes;
    const stop = @min(source.len, cap);
    while (end < stop and source[end] != '\n' and (parent_end == null or base + end < parent_end.?)) : (end += 1) {}
    // A cap landing in a UTF-8 scalar is rounded down: never split a scalar.
    while (end > offset and end < source.len and source[end] & 0xc0 == 0x80) : (end -= 1) {}
    return .{ .end = end, .decisive = end < source.len or source.len >= cap or final or (parent_end != null and base + end >= parent_end.?) };
}
fn escapedAt(source: []const u8, pos: usize, begin: usize) bool {
    var p = pos;
    while (p > begin and source[p - 1] == '\\') : (p -= 1) {}
    return (pos - p) % 2 != 0;
}
fn matchAt(source: []const u8, pos: usize, end: usize, marker: []const u8, begin: usize) bool {
    return pos + marker.len <= end and std.mem.eql(u8, source[pos .. pos + marker.len], marker) and !escapedAt(source, pos, begin);
}
fn findRawMarker(source: []const u8, start: usize, end: usize, marker: []const u8) ?usize {
    var i = start;
    while (i + marker.len <= end) : (i += 1) {
        if (matchAt(source, i, end, marker, start)) return i;
    }
    return null;
}
const CodeSearch = union(enum) { found: usize, missing, partial };
fn codeClose(source: []const u8, start: usize, end: usize, run: usize, decisive: bool) CodeSearch {
    var i = start;
    while (i < end) {
        if (source[i] != '`') {
            i += 1;
            continue;
        }
        const begin = i;
        while (i < end and source[i] == '`') : (i += 1) {}
        if (i == end and !decisive) return .partial;
        if (i == end and end < source.len and source[end] == '`') return .missing;
        if (i - begin == run) return .{ .found = begin };
    }
    return if (decisive) .missing else .partial;
}
fn findMarker(source: []const u8, start: usize, end: usize, marker: []const u8, decisive: bool) ?usize {
    var i = start;
    while (i + marker.len <= end) {
        if (source[i] == '`') {
            const begin = i;
            while (i < end and source[i] == '`') : (i += 1) {}
            if (i == end and !decisive) return null;
            if (!escapedAt(source, begin, start)) switch (codeClose(source, i, end, i - begin, decisive)) {
                .found => |close| {
                    i = close + (i - begin);
                    continue;
                },
                .partial => return null,
                .missing => {},
            };
            continue;
        }
        if (matchAt(source, i, end, marker, start)) return i;
        i += 1;
    }
    return null;
}
fn literal(source: []const u8, base: usize, offset: usize, state: State, end: usize) Step {
    var s = state;
    s.literal_until = base + @max(end, offset + scalarLen(source[offset]));
    s.at_line_start = false;
    return consume(source, base, offset, s);
}

const TableMatch = enum { no, yes, partial };

// Called only for a leading '|'. Inspect source, never consume or rewrite it:
// accepted and rejected headers both go through the ordinary inline scanner.
fn tableMatch(source: []const u8, final: bool) TableMatch {
    const window = source[0..@min(source.len, max_table_line_bytes + 1)];
    const lf = std.mem.indexOfScalar(u8, window, '\n') orelse
        return if (final or window.len > max_table_line_bytes) .no else .partial;
    const header = std.mem.trimEnd(u8, window[0..lf], " \t");
    if (header.len == 1) return .no;
    var cells: usize = 1;
    for (header[1..], 1..) |c, i| {
        if (c == '|' and i + 1 < header.len and !escapedAt(header, i, 1)) cells += 1;
    }

    const rest = source[lf + 1 ..];
    if (rest.len == 0) return if (final) .no else .partial;
    if (rest[0] != '|') return .no;
    const bounded = rest[0..@min(rest.len, max_table_line_bytes + 1)];
    const end = std.mem.indexOfScalar(u8, bounded, '\n') orelse bounded.len;
    if (end > max_table_line_bytes) return .no;
    const incomplete = end == rest.len and !final;
    var i: usize = 1;
    for (0..cells) |cell| {
        while (i < end and (rest[i] == ' ' or rest[i] == '\t')) : (i += 1) {}
        if (i < end and rest[i] == ':') i += 1;
        const begin = i;
        while (i < end and rest[i] == '-') : (i += 1) {}
        if (i - begin < 3) return if (i == end and incomplete) .partial else .no;
        if (i < end and rest[i] == ':') i += 1;
        while (i < end and (rest[i] == ' ' or rest[i] == '\t')) : (i += 1) {}
        if (i == end) {
            if (incomplete) return .partial;
            return if (cell + 1 == cells) .yes else .no;
        }
        if (rest[i] != '|') return .no;
        i += 1;
    }
    // After an optional closing pipe only horizontal whitespace is legal.
    if (std.mem.trim(u8, rest[i..end], " \t").len != 0) return .no;
    return if (incomplete) .partial else .yes;
}

fn inlineMarker(ch: u8) bool {
    return switch (ch) {
        '<', '!', '[', '`', '$', '*', '_', '~', '\\' => true,
        else => false,
    };
}

/// A bounded prefix of sanitized text with constant scanner state and style.
/// Only batch independent glyphs. The slice can end inside a UTF-8 scalar.
pub fn plainRun(bytes: []const u8, state: *const State) usize {
    if (state.at_line_start or state.fence != 0 or state.depth != 0 or state.table != .none or
        state.heading or state.quote or state.escaped) return 0;
    // Ordinary glyphs leave the state unchanged on either side of a
    // literal span. Stop at the next marker so next() decides its meaning.
    var i: usize = 0;
    while (i < bytes.len) {
        const ch = bytes[i];
        if (ch >= 0x20 and ch < 0x7f and !inlineMarker(ch)) {
            i += 1;
        } else if (ch >= 0xe4 and ch <= 0xe9 and bytes.len - i >= 3) {
            // U+4000..U+9FFF are ideographs, never cluster extensions.
            i += 3;
        } else break;
    }
    return i;
}

/// source contains valid, already sanitized UTF-8. offset is a scalar boundary.
/// Tokens cover monotonically increasing source; empty tokens consume syntax.
pub fn next(source: []const u8, base: usize, offset: usize, state: State, final: bool) Step {
    if (offset >= source.len) return if (final) .end else .need_more;
    const absolute = base + offset;
    const ch = source[offset];
    var s = state;
    if (s.literal_table_end != 0) {
        s.at_line_start = ch == '\n';
        if (s.at_line_start and absolute + 1 >= s.literal_table_end) s.literal_table_end = 0;
        return consume(source, base, offset, s);
    }

    // Retain at most three literal leading spaces as a possible fence prefix.
    // Only fences accept indentation; other line-start constructs stay unchanged.
    if (s.at_line_start and ch == ' ' and s.fence_indent < 3) {
        s.fence_indent += 1;
        return consume(source, base, offset, s);
    }
    const indented = s.fence_indent != 0;
    s.fence_indent = 0;
    if (indented and ch != '`' and ch != '~') s.at_line_start = false;

    if (s.fence != 0) {
        // Opening and closing fence runs are tracked while their literal bytes
        // are emitted; only the newline commits a possible closing line.
        if (s.fence_header) {
            if (s.fence_run and ch == s.fence) s.fence_len += 1 else s.fence_run = false;
        } else if (s.at_line_start) {
            s.fence_closing = ch == s.fence;
            s.fence_count = if (s.fence_closing) 1 else 0;
            s.fence_spaces = false;
        } else if (s.fence_closing and ch != '\n') {
            if (!s.fence_spaces and ch == s.fence) s.fence_count += 1 else if (ch == ' ' or ch == '\t') {
                s.fence_spaces = true;
            } else s.fence_closing = false;
        }
        const emitted_style = style(s);
        if (ch == '\n') {
            if (!s.fence_header and s.fence_closing and s.fence_count >= s.fence_len) s.fence = 0;
            s.fence_header = false;
            s.fence_run = false;
            s.fence_closing = false;
            s.at_line_start = true;
        } else s.at_line_start = false;
        const n = scalarLen(ch);
        return .{ .token = .{ .text = source[offset .. offset + n], .start = absolute, .end = absolute + n, .style = emitted_style, .after = s } };
    }
    if (ch == '\n') {
        s.at_line_start = true;
        s.table = if (s.table == .header) .separator else .none;
        s.heading = false;
        s.quote = false;
        s.escaped = false;
        s.literal_until = 0;
        s.depth = 0;
        return consume(source, base, offset, s);
    }
    if (absolute < s.literal_until) {
        s.at_line_start = false;
        return consume(source, base, offset, s);
    }
    if (s.escaped) {
        s.escaped = false;
        s.at_line_start = false;
        return consume(source, base, offset, s);
    }
    if (s.depth > 0) {
        const frame = s.frames[s.depth - 1];
        if (absolute == frame.close) {
            if (frame.kind == .link and !frame.url) {
                s.frames[s.depth - 1].url = true;
                s.frames[s.depth - 1].close = frame.url_end;
                return token(source, base, offset, 1, s, " ", false);
            }
            const before = style(s);
            s.depth -= 1;
            if (frame.kind == .link) return .{ .token = .{ .text = source[offset .. offset + 1], .start = absolute, .end = absolute + 1, .style = before, .after = s } };
            return token(source, base, offset, frame.close_len, s, "", false);
        }
        // Code and URL contents are opaque, including escapes and markup.
        if (frame.kind == .inline_code or (frame.kind == .link and frame.url)) return consume(source, base, offset, s);
    }
    if (s.at_line_start) {
        if (ch == '*') {
            if (offset + 1 == source.len and !final) return .need_more;
            if (offset + 1 < source.len and (source[offset + 1] == ' ' or source[offset + 1] == '\t')) {
                s.at_line_start = false;
                return consume(source, base, offset, s);
            }
        }
        if (ch == '#' or ch == '`' or ch == '~') {
            var run: usize = 0;
            const limit: usize = if (ch == '#') 7 else 3;
            while (offset + run < source.len and run < limit and source[offset + run] == ch) : (run += 1) {}
            if (offset + run == source.len and run < limit and !final) return .need_more;
            if (ch == '#' and run >= 1 and run <= 6) {
                if (offset + run == source.len and !final) return .need_more;
                if (offset + run < source.len and source[offset + run] == ' ') {
                    s.heading = true;
                    s.at_line_start = false;
                    return token(source, base, offset, run + 1, s, "", false);
                }
            }
            if ((ch == '`' or ch == '~') and run == 3) {
                s.fence = ch;
                s.fence_len = 1;
                s.fence_header = true;
                s.fence_run = true;
                s.at_line_start = false;
                return consume(source, base, offset, s);
            }
        }
        if (ch == '|' and s.table == .none) switch (tableMatch(source[offset..], final)) {
            .partial => return .need_more,
            .yes => s.table = .header,
            .no => {},
        };
        s.at_line_start = false;
        if (ch == '>') {
            s.quote = true;
            return token(source, base, offset, 1, s, "│", false);
        }
    }
    if (ch == '\\') {
        s.escaped = true;
        return consume(source, base, offset, s);
    }
    // A non-image exclamation mark is ordinary; only its next byte matters.
    if (ch == '!') {
        if (offset + 1 == source.len and !final) return .need_more;
        if (offset + 1 == source.len or source[offset + 1] != '[') return consume(source, base, offset, s);
    }
    // Ordinary characters have no lookahead: long plain lines remain linear.
    if (!inlineMarker(ch)) return consume(source, base, offset, s);
    const parent_end: ?usize = if (s.depth == 0) null else s.frames[s.depth - 1].close;
    const bounds = boundary(source, offset, final, parent_end, base);
    const end = bounds.end;

    // Protect the contents of a simple paired HTML element as well as its tags.
    // This deliberately does not attempt a general HTML grammar.
    if (ch == '<' and offset + 1 < end and std.ascii.isAlphabetic(source[offset + 1])) {
        var name_end = offset + 2;
        while (name_end < end and (std.ascii.isAlphanumeric(source[name_end]) or source[name_end] == '-')) : (name_end += 1) {}
        if (findRawMarker(source, name_end, end, ">")) |opening_end| {
            if (opening_end > offset and source[opening_end - 1] == '/') return literal(source, base, offset, s, opening_end + 1);
            var p = opening_end + 1;
            while (p + 2 + name_end - offset - 1 <= end) : (p += 1) {
                const name = source[offset + 1 .. name_end];
                if (source[p] == '<' and source[p + 1] == '/' and p + 2 + name.len < end and std.mem.eql(u8, source[p + 2 .. p + 2 + name.len], name) and source[p + 2 + name.len] == '>') return literal(source, base, offset, s, p + 3 + name.len);
            }
        }
        if (!bounds.decisive) return .need_more;
        return literal(source, base, offset, s, end);
    }
    if (ch == '`') {
        var run: usize = 0;
        while (offset + run < end and source[offset + run] == '`') : (run += 1) {}
        if (offset + run == end and !bounds.decisive) return .need_more;
        switch (codeClose(source, offset + run, end, run, bounds.decisive)) {
            .partial => return .need_more,
            .missing => return literal(source, base, offset, s, end),
            .found => |close| {
                if (s.depth >= depth_limit) return literal(source, base, offset, s, close + run);
                s.frames[s.depth] = .{ .kind = .inline_code, .close = base + close, .close_len = run };
                s.depth += 1;
                return token(source, base, offset, run, s, "", false);
            },
        }
    }
    // Unsupported constructs are opaque literal regions. A bounded unterminated
    // region is frozen literally, not recursively reinterpreted.
    if (ch == '!' and offset + 1 == source.len and !final) return .need_more;
    if (ch == '$' or ch == '<' or (ch == '!' and offset + 1 < source.len and source[offset + 1] == '[') or (ch == '[' and offset + 1 < source.len and source[offset + 1] == '^')) {
        const image = ch == '!';
        const footnote = ch == '[';
        const closing: []const u8 = if (image) ")" else if (footnote) "]" else if (ch == '<') ">" else source[offset .. offset + 1];
        const search = offset + if (image or footnote) @as(usize, 2) else 1;
        if (findRawMarker(source, search, end, closing)) |close| return literal(source, base, offset, s, close + closing.len);
        if (!bounds.decisive) return .need_more;
        return literal(source, base, offset, s, end);
    }
    if (ch == '[') {
        if (findMarker(source, offset + 1, end, "]", bounds.decisive)) |middle| {
            // A `]` at the current chunk edge can still be followed by `(`.
            if (middle + 1 == end) {
                if (!bounds.decisive) return .need_more;
                return literal(source, base, offset, s, middle + 1);
            }
            if (source[middle + 1] != '(') return literal(source, base, offset, s, middle + 1);
            if (findMarker(source, middle + 2, end, ")", bounds.decisive)) |close| {
                if (s.depth < depth_limit) {
                    s.frames[s.depth] = .{ .kind = .link, .close = base + middle, .close_len = 1, .url_end = base + close };
                    s.depth += 1;
                    return token(source, base, offset, 1, s, "", false);
                }
                return literal(source, base, offset, s, close + 1);
            }
        }
        if (!bounds.decisive) return .need_more;
        return literal(source, base, offset, s, end);
    }
    if (ch == '*' or ch == '_' or ch == '~') {
        if (offset + 1 == source.len and !final) return .need_more;
        const doubled = offset + 1 < source.len and source[offset + 1] == ch;
        if (ch == '~' and !doubled) return consume(source, base, offset, s);
        const n: usize = if (doubled) 2 else 1;
        const marker = source[offset .. offset + n];
        if (findMarker(source, offset + n, end, marker, bounds.decisive)) |close| {
            if (close == offset + n) return literal(source, base, offset, s, close + n);
            if (s.depth < depth_limit) {
                s.frames[s.depth] = .{ .kind = if (ch == '~') .strike else if (doubled) .strong else .italic, .close = base + close, .close_len = @intCast(n) };
                s.depth += 1;
                return token(source, base, offset, n, s, "", false);
            }
            return literal(source, base, offset, s, close + n);
        }
        if (!bounds.decisive) return .need_more;
        return literal(source, base, offset, s, end);
    }
    return consume(source, base, offset, s);
}
