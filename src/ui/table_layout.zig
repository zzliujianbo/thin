//! Pure, line-at-a-time terminal table layout. Null asks the caller to keep
//! the original line; allocations are never retained in a scanner checkpoint.
const std = @import("std");
const schema = @import("table_plan.zig");
const text = @import("text.zig");
const scan = @import("whitelist.zig");
const output = @import("markdown_writer.zig");
const clean = @import("../util/display_text.zig");
const theme = @import("theme.zig");
const Allocator = std.mem.Allocator;

const Plan = schema.Plan;
const Kind = schema.Kind;
const max_line_bytes = scan.max_table_line_bytes;
const min_width = 4;
const gap = " | ";
const Cells = struct {
    items: [schema.max_cells][]const u8 = undefined,
    count: u8 = 0,

    fn add(self: *Cells, s: []const u8) bool {
        if (self.count == self.items.len) return false;
        self.items[self.count] = std.mem.trim(u8, s, " \t");
        self.count += 1;
        return true;
    }
};

fn split(line: []const u8) ?Cells {
    if (line.len > max_line_bytes) return null;
    const view = std.unicode.Utf8View.init(line) catch return null;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (cp == '\n' or cp != clean.displayCodepoint(cp)) return null;
    const s = std.mem.trim(u8, line, " \t");
    if (s.len == 0) return null;
    const leading = s[0] == '|';
    var begin: usize = @intFromBool(leading);
    var i = begin;
    var ticks: usize = 0;
    var cells: Cells = .{};
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (c == '`') {
            const start = i - 1;
            while (i < s.len and s[i] == '`') i += 1;
            if (ticks == 0) ticks = i - start else if (ticks == i - start) ticks = 0;
        } else if (ticks == 0 and c == '\\') {
            // Keep the original bytes for the whitelist; only suppress the
            // structural meaning of the next ASCII punctuation here.
            if (i < s.len and s[i] < 0x80) i += 1;
        } else if (ticks == 0 and c == '|') {
            if (!cells.add(s[begin .. i - 1])) return null;
            begin = i;
        }
    }
    if (ticks != 0 or (!leading and cells.count == 0)) return null;
    if (begin < s.len and !cells.add(s[begin..])) return null;
    return if (cells.count == 0) null else cells;
}

fn alignment(s: []const u8) ?schema.Alignment {
    const left = std.mem.startsWith(u8, s, ":");
    const right = std.mem.endsWith(u8, s, ":");
    if (s.len < 3 + @as(usize, @intFromBool(left)) + @intFromBool(right)) return null;
    for (s[@intFromBool(left) .. s.len - @intFromBool(right)]) |c| if (c != '-') return null;
    return if (right) (if (left) .center else .right) else .left;
}

const Inline = struct {
    source: []const u8,
    state: scan.State = .{ .at_line_start = false },
    offset: usize = 0,

    fn next(self: *Inline) ?scan.Token {
        if (self.offset == self.source.len) return null;
        const t = scan.next(self.source, 0, self.offset, self.state, true).token;
        self.state = t.after;
        self.offset = t.end;
        return t;
    }
};

// Apply to visible scalars, including across markup boundaries. Conservatively
// wrapping an emoji is fine, but reserving its width for alignment is not.
const WidthGuard = struct {
    exact: bool,
    after_tab: bool = false,

    fn accepts(self: *WidthGuard, scalar: []const u8) bool {
        if (scalar[0] >= 0x80) {
            const cp = clean.decode(scalar, 0).cp;
            if (self.exact and (cp == 0x200d or (cp >= 0x1f1e6 and cp <= 0x1f1ff) or (cp >= 0x1f3fb and cp <= 0x1f3ff))) return false;
            // Writer commits expanded tab spaces rather than staging the last
            // space. An extender after it need not measure like the source TAB.
            if (self.after_tab) {
                var space = text.ClusterState.init(' ', 0);
                if (space.accept(cp)) return false;
            }
        }
        self.after_tab = scalar[0] == '\t';
        return true;
    }
};

const Size = struct { natural: usize = 0, widest: usize = 0, description: bool = false };
fn measure(s: []const u8, exact: bool) ?Size {
    // Whitelist tokens remove syntax or replace one byte with a space; their
    // concatenation never grows the source. Measure across style boundaries.
    const dotted = "◌";
    var buf: [dotted.len + max_line_bytes]u8 = undefined;
    var len: usize = dotted.len;
    var it: Inline = .{ .source = s };
    var guard: WidthGuard = .{ .exact = exact };
    while (it.next()) |t| {
        if (t.text.len == 0) continue;
        if (!guard.accepts(t.text)) return null;
        @memcpy(buf[len..][0..t.text.len], t.text);
        len += t.text.len;
    }
    var size: Size = .{ .description = descriptive(buf[dotted.len..len]) };
    var i: usize = dotted.len;
    if (i < len and text.ClusterState.init(clean.decode(buf[0..len], i).cp, 0).width == 0) {
        @memcpy(buf[0..dotted.len], dotted);
        i = 0;
    }
    while (i < len) {
        const c = text.nextCluster(buf[0..len], i, size.natural);
        size.widest = @max(size.widest, c.width);
        size.natural += c.width;
        i = c.end;
    }
    return size;
}

fn descriptive(s: []const u8) bool {
    for ([_][]const u8{ "说明", "描述", "备注", "description", "notes" }) |word|
        if (std.ascii.eqlIgnoreCase(s, word)) return true;
    return false;
}

/// A provided sample must be a complete first body row. Pass null if there
/// is no such row available: planning never needs the rest of the table.
pub fn plan(header: []const u8, separator: []const u8, sample: ?[]const u8, columns: usize) ?Plan {
    const h = split(header) orelse return null;
    const sep = split(separator) orelse return null;
    if (sep.count != h.count) return null;
    const body = if (sample) |s| split(s) orelse return null else null;
    if (body) |b| if (b.count != h.count) return null;
    var p: Plan = .{ .count = h.count, .columns = @intCast(@min(columns, 512)) };
    var used = gap.len * (@as(usize, h.count) - 1);
    var natural: [schema.max_cells]usize = undefined;
    var extra: [schema.max_cells]usize = undefined;
    for (0..h.count) |i| {
        p.alignments[i] = alignment(sep.items[i]) orelse return null;
        const exact = i + 1 < h.count or p.alignments[i] != .left;
        const label = measure(h.items[i], exact) orelse return null;
        const value = if (body) |b| measure(b.items[i], exact) orelse return null else Size{};
        const min = @max(min_width, label.widest, value.widest);
        used += min;
        if (used > p.columns) return null;
        p.widths[i] = @intCast(min);
        natural[i] = @max(label.natural, value.natural);
        extra[i] = if (label.description) 24 else 8;
    }
    // First fit observed content; only then spend spare width on future rows.
    // A short ID column should not cause a measured description to wrap.
    for ([_][]const usize{ natural[0..h.count], extra[0..h.count] }) |goals| {
        while (used < p.columns) {
            const before = used;
            for (goals, 0..) |want, i| {
                if (p.widths[i] >= want) continue;
                p.widths[i] += 1;
                used += 1;
                if (used == p.columns) break;
            }
            if (before == used) break;
        }
    }
    return p;
}

fn renderCell(w: *output.Writer, s: []const u8, base: output.Tone, exact: bool) !?usize {
    var it: Inline = .{ .source = s };
    var guard: WidthGuard = .{ .exact = exact };
    while (it.next()) |t| {
        if (t.text.len == 0) continue;
        if (!guard.accepts(t.text)) return null;
        var style = t.style;
        if (style.tone == .normal) style.tone = base;
        if (!std.meta.eql(w.style, style)) try w.setStyle(style);
        // Each visible whitelist token is a scalar. Intercept oversized
        // clusters while staged, BEFORE Writer's '?' substitution on flush.
        try w.emit(t.text);
        if (w.cluster) |c| if (c.width > w.columns) return null;
    }
    try w.finish();
    var widest: usize = 0;
    for (w.lines.items) |part| widest = @max(widest, text.styledWidth(part));
    return if (widest <= w.columns) widest else null;
}

fn leftPadding(align_: schema.Alignment, slack: usize) usize {
    return switch (align_) {
        .left => 0,
        .right => slack,
        .center => slack / 2,
    };
}

pub const Page = struct {
    lines: [][]const u8,
    total: usize,
    /// Maximum displayed width across ALL rows, including undelivered ones.
    widest: usize,

    pub fn deinit(self: Page, a: Allocator) void {
        for (self.lines) |line| a.free(line);
        a.free(self.lines);
    }
};

/// Cell wrapping validates the whole logical line; only assemble the requested
/// range of final strings. No allocations survive outside the returned page.
pub fn rowPage(a: Allocator, p: Plan, line: []const u8, kind: Kind, ansi: bool, tone: output.Tone, skip: usize, take: usize) !?Page {
    const cells = split(line) orelse return null;
    if (cells.count != p.count) return null;
    var used = gap.len * (@as(usize, cells.count) - 1);
    const base: output.Tone = switch (kind) {
        .header => .table_header,
        .separator => .muted,
        .body => tone,
    };
    var writers: [schema.max_cells]output.Writer = undefined;
    var n: usize = 0;
    defer for (writers[0..n]) |*w| w.deinit();
    var height: usize = 1;
    var last_content: usize = 0;
    for (0..cells.count) |i| {
        if (p.widths[i] < min_width) return null;
        used += p.widths[i];
        if (used > p.columns or p.columns > 512) return null;
        if (kind == .separator) {
            if ((alignment(cells.items[i]) orelse return null) != p.alignments[i]) return null;
        } else {
            const w = &writers[i];
            w.* = .{ .a = a, .columns = p.widths[i], .ansi = ansi };
            n += 1;
            last_content = try renderCell(w, cells.items[i], base, i + 1 < cells.count or p.alignments[i] != .left) orelse return null;
            height = @max(height, w.lines.items.len);
        }
    }
    // Use the same palette as the cells for alignment padding and separators.
    const sgr = if (ansi) output.baseSgr(base) else "";
    const first = @min(skip, height);
    const result = try a.alloc([]const u8, @min(take, height - first));
    var completed: usize = 0;
    errdefer {
        for (result[0..completed]) |s| a.free(s);
        a.free(result);
    }
    for (result, first..) |*dst, y| {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(a);
        try row.appendSlice(a, sgr);
        for (0..cells.count) |i| {
            if (i != 0) try row.appendSlice(a, if (kind == .separator) "-|-" else gap);
            const width = p.widths[i];
            if (kind == .separator) {
                try row.appendNTimes(a, '-', width);
                continue;
            }
            const parts = writers[i].lines.items;
            const part = if (y < parts.len) parts[y] else "";
            const slack = width - text.styledWidth(part);
            const left = leftPadding(p.alignments[i], slack);
            try row.appendNTimes(a, ' ', left);
            try row.appendSlice(a, part);
            if (i + 1 < cells.count) {
                try row.appendSlice(a, sgr);
                try row.appendNTimes(a, ' ', slack - left);
            }
        }
        if (ansi) try row.appendSlice(a, theme.reset);
        dst.* = try row.toOwnedSlice(a);
        completed += 1;
    }
    // All but the last column are fully padded. The last column's occupied
    // extent (left pad + content) is monotone in its content width.
    const last = cells.count - 1;
    const slack = p.widths[last] - last_content;
    return .{ .lines = result, .total = height, .widest = if (kind == .separator) used else used - slack + leftPadding(p.alignments[last], slack) };
}
