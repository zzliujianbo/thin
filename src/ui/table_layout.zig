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

    const Part = struct { text: []const u8, style: output.Style };

    fn next(self: *Inline, allow_run: bool) ?Part {
        if (self.offset == self.source.len) return null;
        const rest = self.source[self.offset..];
        const n = if (allow_run) scan.plainRun(rest, &self.state) else 0;
        if (n > 0) {
            self.offset += n;
            return .{ .text = rest[0..n], .style = .{} };
        }
        const t = scan.next(self.source, 0, self.offset, self.state, true).token;
        self.state = t.after;
        self.offset = t.end;
        return .{ .text = t.text, .style = t.style };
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

const max_columns = 512;
const Widths = [schema.max_cells]u16;
fn Cell(comptime score: bool) type {
    return struct {
        natural: usize = 0,
        widest: usize = 0,
        heights: if (score) [max_columns + 1]u16 else void = undefined,

        fn height(c: *const @This(), width: usize) u16 {
            return if (width >= c.natural) 1 else c.heights[width];
        }
    };
}
fn measure(comptime score: bool, s: []const u8, exact: bool, cols: usize, cell: *Cell(score)) bool {
    // Whitelist tokens remove syntax or replace one byte with a space; their
    // concatenation never grows the source. Measure across style boundaries.
    const dotted = "◌";
    var buf: [dotted.len + max_line_bytes]u8 = undefined;
    var len: usize = dotted.len;
    var it: Inline = .{ .source = s };
    var guard: WidthGuard = .{ .exact = exact };
    while (it.next(true)) |t| {
        if (t.text.len == 0) continue;
        if (!guard.accepts(t.text)) return false;
        @memcpy(buf[len..][0..t.text.len], t.text);
        len += t.text.len;
    }
    var advances: if (score) [max_line_bytes]u16 else void = undefined;
    var count: usize = 0;
    var has_tabs = false;
    var i: usize = dotted.len;
    if (i < len and text.ClusterState.init(clean.decode(buf[0..len], i).cp, 0).width == 0) {
        @memcpy(buf[0..dotted.len], dotted);
        i = 0;
    }
    while (i < len) {
        const c = text.nextCluster(buf[0..len], i, cell.natural);
        if (c.width > cols) return false;
        // Zero denotes a TAB: its advance depends on the *wrapped* column.
        if (score and c.width != 0) {
            advances[count] = if (buf[i] == '\t') 0 else @intCast(c.width);
            has_tabs = has_tabs or advances[count] == 0;
            count += 1;
        }
        cell.widest = @max(cell.widest, c.width);
        cell.natural += c.width;
        i = c.end;
    }
    const min = @max(min_width, cell.widest);
    if (min > cols) return false;
    if (!score) return true;
    const limit = @min(cols + 1, cell.natural);
    if (limit <= min) return true;
    // For fixed advances, map each terminal column to the preceding whole
    // cluster boundary. Each candidate width then costs one lookup per row.
    if (!has_tabs and cell.natural <= max_line_bytes) {
        var boundary: [max_line_bytes]u16 = undefined;
        var x: usize = 0;
        for (advances[0..count]) |step| {
            @memset(boundary[x..][0..step], @intCast(x));
            x += step;
        }
        for (min..limit) |w| {
            var lines: u16 = 1;
            x = 0;
            while (x + w < cell.natural) : (lines += 1) x = boundary[x + w];
            cell.heights[w] = lines;
        }
        return true;
    }
    // Tab stops depend on the wrapped column. Simulate each row directly.
    for (min..limit) |w| {
        var lines: u16 = 1;
        var x: usize = 0;
        for (advances[0..count]) |step| {
            const advance = if (step == 0) 4 - x % 4 else step;
            if (x + advance > w) {
                lines += 1;
                x = 0;
            }
            x += if (step == 0) 4 - x % 4 else step;
        }
        cell.heights[w] = lines;
    }
    return true;
}

/// Seed the layout from the header and optional first complete body row.
pub fn plan(header: []const u8, separator: []const u8, sample: ?[]const u8, columns: usize) ?Plan {
    return (sizing(header, separator, sample, columns) orelse return null).initial;
}

pub fn sizing(header: []const u8, separator: []const u8, sample: ?[]const u8, columns: usize) ?Sizing {
    return inspect(true, header, separator, sample, columns);
}

pub fn usedWidth(p: Plan) usize {
    var used = gap.len * (@as(usize, p.count) -| 1);
    for (p.widths[0..p.count]) |width| used += width;
    return used;
}

// Share spare cells only between columns that still have text to fit.
fn grow(widths: []u16, natural: []const u16, spare: usize) void {
    var left = spare;
    while (left != 0) {
        const before = left;
        for (widths, natural) |*w, want| {
            if (w.* >= want) continue;
            w.* += 1;
            left -= 1;
            if (left == 0) return;
        }
        if (left == before) return;
    }
}

/// Retain only per-column measurements while a table can still reflow.
/// Printed rows carry just their final Plan in the scanner checkpoint.
pub const Sizing = struct {
    initial: Plan,
    minima: Widths,
    natural: Widths,
    more_rows: bool = false,

    pub fn include(self: *Sizing, line: []const u8) bool {
        const p = self.initial;
        const cells = split(line) orelse return false;
        if (cells.count != p.count) return false;
        var next = self.*;
        var used = gap.len * (@as(usize, cells.count) - 1);
        for (cells.items[0..cells.count], 0..) |value, i| {
            var cell: Cell(false) = .{};
            const exact = i + 1 < cells.count or p.alignments[i] != .left;
            if (!measure(false, value, exact, p.columns, &cell)) return false;
            next.minima[i] = @max(next.minima[i], @as(u16, @intCast(cell.widest)));
            used += next.minima[i];
            if (used > p.columns) return false;
            next.natural[i] = @max(next.natural[i], @as(u16, @intCast(cell.natural)));
        }
        next.more_rows = true;
        self.* = next;
        return true;
    }

    pub fn result(self: *const Sizing) Plan {
        // The header/first-row score is exact for a single-row table. With
        // more rows, fit short columns first, sharing the rest among long
        // columns independently of which row contained the longest cell.
        var p = self.initial;
        if (!self.more_rows) return p;
        p.widths = self.natural;
        if (usedWidth(p) <= p.columns) return p;
        p.widths = self.minima;
        grow(p.widths[0..p.count], self.natural[0..p.count], p.columns - usedWidth(p));
        return p;
    }
};

/// After a prefix has been printed, only unused space is available for growth.
pub fn extend(p: *Plan, line: []const u8) bool {
    var pending = Sizing{ .initial = p.*, .minima = p.widths, .natural = p.widths };
    if (!pending.include(line)) return false;
    p.* = pending.result();
    return true;
}

/// An undecided table must pass the same header checks, but has no widths to freeze yet.
pub fn headerFits(header: []const u8, separator: []const u8, columns: usize) bool {
    return inspect(false, header, separator, null, columns) != null;
}

fn inspect(comptime score_heights: bool, header: []const u8, separator: []const u8, sample: ?[]const u8, columns: usize) ?Sizing {
    const h = split(header) orelse return null;
    const sep = split(separator) orelse return null;
    if (sep.count != h.count) return null;
    const body = if (sample) |s| split(s) orelse return null else null;
    if (body) |b| if (b.count != h.count) return null;
    var p: Plan = .{ .count = h.count, .columns = @intCast(@min(columns, max_columns)) };
    const gaps = gap.len * (@as(usize, h.count) - 1);
    const budget = p.columns -| gaps;
    if (budget < h.count * min_width) return null;
    var labels: [schema.max_cells]Cell(score_heights) = @splat(.{});
    var values: [schema.max_cells]Cell(score_heights) = @splat(.{});
    var minima: Widths = @splat(0);
    var used: usize = 0;
    var fitted: usize = 0;
    for (0..h.count) |i| {
        p.alignments[i] = alignment(sep.items[i]) orelse return null;
        const exact = i + 1 < h.count or p.alignments[i] != .left;
        if (!measure(score_heights, h.items[i], exact, budget, &labels[i])) return null;
        if (body) |b| if (!measure(score_heights, b.items[i], exact, budget, &values[i])) return null;
        minima[i] = @intCast(@max(min_width, labels[i].widest, values[i].widest));
        used += minima[i];
        if (used > budget) return null;
        if (!score_heights) continue;
        p.widths[i] = @intCast(@max(minima[i], labels[i].natural, values[i].natural));
        fitted += p.widths[i];
    }
    const natural = p.widths;
    if (score_heights and fitted > budget) {
        // Walk the feasible header/body height pairs. Tightening the header
        // only increases its required widths; the body's best feasible height
        // can only relax. Each pointer traverses at most one window width.
        var hw = minima;
        var bw: Widths = undefined;
        var body_height: u16 = 1;
        for (0..h.count) |i| {
            bw[i] = @intCast(@min(@max(minima[i], values[i].natural), budget - used + minima[i]));
            body_height = @max(body_height, values[i].height(bw[i]));
        }
        var best: usize = std.math.maxInt(usize);
        while (true) {
            var need: usize = 0;
            var header_height: u16 = 1;
            var next_body: u16 = std.math.maxInt(u16);
            for (0..h.count) |i| {
                while (bw[i] > minima[i] and values[i].height(bw[i] - 1) <= body_height) bw[i] -= 1;
                if (bw[i] > hw[i]) next_body = @min(next_body, values[i].height(bw[i] - 1));
                need += @max(hw[i], bw[i]);
                header_height = @max(header_height, labels[i].height(hw[i]));
            }
            if (need > budget) {
                if (next_body == std.math.maxInt(u16)) break;
                body_height = next_body;
                continue;
            }
            const score = @as(usize, header_height) + body_height;
            if (score < best or (score == best and need < fitted)) {
                for (0..h.count) |i| p.widths[i] = @max(hw[i], bw[i]);
                best = score;
                fitted = need;
            }
            if (header_height == 1) break;
            var possible = true;
            for (0..h.count) |i| {
                const limit = budget - used + minima[i];
                while (hw[i] < limit and labels[i].height(hw[i]) >= header_height) hw[i] += 1;
                if (labels[i].height(hw[i]) >= header_height) possible = false;
            }
            if (!possible) break;
        }
        grow(p.widths[0..h.count], natural[0..h.count], budget - fitted);
    }
    return .{ .initial = p, .minima = minima, .natural = natural };
}

fn renderCell(w: *output.Writer, s: []const u8, base: output.Tone, exact: bool) !?usize {
    var it: Inline = .{ .source = s };
    var guard: WidthGuard = .{ .exact = exact };
    while (it.next(w.cluster == null or !w.cluster.?.awaitZWJ)) |t| {
        if (t.text.len == 0) continue;
        if (!guard.accepts(t.text)) return null;
        var style = t.style;
        if (style.tone == .normal) style.tone = base;
        if (!std.meta.eql(w.style, style)) try w.setStyle(style);
        // Process joined scalars separately so an oversized cluster is
        // rejected before the writer can substitute '?' on flush.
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
        .body, .ruled_body => tone,
    };
    var writers: [schema.max_cells]output.Writer = undefined;
    var n: usize = 0;
    defer for (writers[0..n]) |*w| w.deinit();
    var height: usize = 1;
    var last_content: usize = 0;
    for (0..cells.count) |i| {
        if (p.widths[i] < min_width) return null;
        used += p.widths[i];
        if (used > p.columns or p.columns > max_columns) return null;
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
    // The divider belongs to the following validated source row. Its ACK
    // advances only layout_part, never source bytes or the next row's stage.
    const rule_rows: usize = @intFromBool(kind == .ruled_body);
    height += rule_rows;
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
        const rule = kind == .separator or y < rule_rows;
        try row.appendSlice(a, if (rule and ansi) output.baseSgr(.muted) else sgr);
        for (0..cells.count) |i| {
            if (i != 0) try row.appendSlice(a, if (rule) "-|-" else gap);
            const width = p.widths[i];
            if (rule) {
                try row.appendNTimes(a, '-', width);
                continue;
            }
            const parts = writers[i].lines.items;
            const part_index = y - rule_rows;
            const part = if (part_index < parts.len) parts[part_index] else "";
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
    return .{ .lines = result, .total = height, .widest = if (kind == .separator or rule_rows != 0) used else used - slack + leftPadding(p.alignments[last], slack) };
}
