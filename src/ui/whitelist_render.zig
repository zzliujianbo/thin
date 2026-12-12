//! Shared bounded scanner-to-terminal writer bridge.
const std = @import("std");
const scan = @import("whitelist.zig");
const output = @import("markdown_writer.zig");
const layout = @import("table_layout.zig");
const Plan = @import("table_plan.zig").Plan;
const text = @import("text.zig");

pub const max_cluster_source_bytes: usize = 4096;
pub const max_row_source_bytes: usize = 64 * 1024;
pub const Checkpoint = struct { end: usize, state: scan.State };
pub const Row = struct {
    text: []const u8,
    start: usize,
    end: usize,
    checkpoint: scan.State,
    complete: bool,
    /// Printing the following content can wrap natively at this boundary.
    /// A tab moved off a short row needs an explicit break. Release uses `complete`.
    soft_wrap: bool,
    /// Display-only adjacency across a wrapped literal preview, never ACK proof.
    preview_continuation: bool = false,
    /// Display cells written, including padding but excluding SGR bytes.
    cells: usize,
};
pub const Result = struct {
    rows: []Row,
    consumed: usize,
    work: usize,
    metadata: ?Checkpoint,
    waiting_table: ?usize,
};
const TraceRecord = union(enum) {
    token: Checkpoint,
    // Every byte since the previous record (or seed) keeps its scanner state.
    ascii_end: usize,
};
const Sink = struct {
    a: std.mem.Allocator,
    writer: *output.Writer,
    rows: std.ArrayList(Row) = .empty,
    trace: std.ArrayList(TraceRecord) = .empty,
    base: usize,
    seed: Checkpoint,
    preview: bool = false,
    literal_preview: bool = false,
    previous_origin_end: ?usize = null,
    max_rows: ?usize,
    overflow: bool = false,
    fn emitAscii(self: *Sink, bytes: []const u8, start: usize) !void {
        const end = start + bytes.len;
        try self.trace.append(self.a, .{ .ascii_end = end });
        if (!std.meta.eql(self.writer.style, output.Style{})) try self.writer.setStyle(.{});
        try self.writer.emitSourced(bytes, start, end, true);
    }

    fn onRow(ctx: *anyopaque, line: []const u8, _: usize) output.Error!void {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        if (self.max_rows) |max_rows| {
            if (self.rows.items.len >= max_rows) {
                self.a.free(line);
                self.overflow = true;
                return;
            }
        }
        const end = self.writer.origin_end;
        var cp = self.seed;
        var covered: usize = 0;
        for (self.trace.items) |item| {
            switch (item) {
                .token => |token| {
                    if (token.end > end) break;
                    cp = token;
                },
                .ascii_end => |run_end| {
                    // Leave a partially displayed run in the trace; the new
                    // seed becomes its start for the next row callback.
                    if (end < run_end) {
                        cp.end = @max(cp.end, end);
                        break;
                    }
                    cp.end = run_end;
                },
            }
            covered += 1;
        }
        const start = if (self.rows.items.len == 0) self.base else self.rows.items[self.rows.items.len - 1].end;
        try self.rows.append(self.a, .{
            .text = line,
            .start = start,
            .end = cp.end,
            .checkpoint = cp.state,
            .complete = !self.preview,
            .soft_wrap = self.writer.row_soft_wrap,
            .preview_continuation = self.literal_preview and !self.writer.origin_synthetic and self.previous_origin_end == self.writer.origin_start,
            .cells = self.writer.col,
        });
        self.previous_origin_end = if (self.writer.origin_synthetic) null else end;
        self.seed = cp;
        const remaining = self.trace.items.len - covered;
        std.mem.copyForwards(TraceRecord, self.trace.items[0..remaining], self.trace.items[covered..]);
        self.trace.shrinkRetainingCapacity(remaining);
    }
};

/// `source` is the entire retained window, including lookahead beyond quantum.
pub fn render(a: std.mem.Allocator, source: []const u8, base: usize, state: scan.State, final: bool, columns: usize, ansi: bool, tone: output.Tone, quantum: usize, max_rows: usize) !Result {
    return renderWithPlanCache(a, source, base, state, final, columns, ansi, tone, quantum, max_rows, null);
}

pub fn renderWithPlanCache(a: std.mem.Allocator, source: []const u8, base: usize, state: scan.State, final: bool, columns: usize, ansi: bool, tone: output.Tone, quantum: usize, max_rows: usize, cache: ?*TablePlanCache) !Result {
    if (max_rows == 0) return error.MarkdownRenderLimit;
    return renderImpl(a, source, base, state, final, columns, ansi, tone, quantum, max_rows, cache);
}

/// Complete static rendering uses the same scanner without streaming budgets.
pub fn renderAll(a: std.mem.Allocator, source: []const u8, columns: usize, ansi: bool, tone: output.Tone) !Result {
    return renderImpl(a, source, 0, .{}, true, columns, ansi, tone, source.len, null, null);
}

fn plain(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == ' ';
}

const ListLine = enum { item, indent, other, partial };

/// Classify only the line prefix, never a wrapped terminal row. Nine digits
/// is the Markdown limit; even a never-ending numeric stream is bounded.
fn listLine(bytes: []const u8, final: bool) ListLine {
    var i: usize = 0;
    while (i < bytes.len and i < 3 and bytes[i] == ' ') : (i += 1) {}
    if (i == bytes.len) return if (final) .other else .partial;
    const fallback: ListLine = if (i != 0 or bytes[i] == '\t' or bytes[i] == ' ') .indent else .other;
    if (std.ascii.isDigit(bytes[i])) {
        const start = i;
        while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) if (i - start == 9) return fallback;
        if (i == bytes.len) return if (final) fallback else .partial;
        if (bytes[i] != '.' and bytes[i] != ')') return fallback;
    } else if (bytes[i] != '-' and bytes[i] != '+' and bytes[i] != '*') return fallback;
    i += 1;
    if (i == bytes.len) return if (final) fallback else .partial;
    return if (bytes[i] == ' ' or bytes[i] == '\t') .item else fallback;
}

const ReadyLine = struct { bytes: []const u8, used: usize };
const Line = union(enum) {
    ready: ReadyLine,
    partial,
    too_long,
};

fn boundedLine(bytes: []const u8, final: bool) Line {
    const prefix = bytes[0..@min(bytes.len, scan.max_table_line_bytes + 1)];
    if (std.mem.indexOfScalar(u8, prefix, '\n')) |lf| return .{ .ready = .{ .bytes = prefix[0..lf], .used = lf + 1 } };
    if (prefix.len > scan.max_table_line_bytes) return .too_long;
    return if (final) .{ .ready = .{ .bytes = prefix, .used = prefix.len } } else .partial;
}

/// One append-only Body generation owns this value. Absolute offsets survive
/// buffer moves and prefix retirement; no source slices or ACK state are cached.
pub const TablePlanCache = struct {
    const Entry = struct { start: usize, sizing: layout.Sizing, used: usize, count: usize };
    entry: ?Entry = null,
    scores: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},

    fn get(self: *const TablePlanCache, start: usize, columns: usize) ?Entry {
        const entry = self.entry orelse return null;
        return if (entry.start == start and entry.sizing.initial.columns == columns) entry else null;
    }

    pub fn previewPlan(self: *const TablePlanCache, start: usize, columns: usize) ?Plan {
        return (self.get(start, columns) orelse return null).sizing.result();
    }
};

const TablePreview = struct {
    plan: Plan,
    lines: []const u8,
    count: usize,
    partial: []const u8,
};
const Preparation = union(enum) { ready, fallback, wait, preview: TablePreview };

// A final unterminated line counts at EOF. A partial line never affects widths.
fn prepare(bytes: []const u8, final: bool, columns: usize, s: *scan.State, start: usize, cache: ?*TablePlanCache, comptime makePlan: @TypeOf(layout.sizing)) Preparation {
    const header = switch (boundedLine(bytes, final)) {
        .ready => |r| r,
        .partial => return .wait,
        .too_long => return .fallback,
    };
    const after = bytes[header.used..];
    if (after.len == 0) return if (final) .fallback else .wait;
    if (after[0] != '|') return .fallback;
    const sep = switch (boundedLine(after, final)) {
        .ready => |r| r,
        .partial => {
            for (after) |c| switch (c) {
                ' ', '\t', '|', '-', ':' => {},
                else => return .fallback,
            };
            return .wait;
        },
        .too_long => return .fallback,
    };
    const rest = bytes[header.used + sep.used ..];
    const candidate = rest.len != 0 and rest[0] == '|';
    const sample: ?ReadyLine = if (candidate) switch (boundedLine(rest, final)) {
        .ready => |r| r,
        .too_long => return .fallback,
        .partial => null,
    } else null;
    if (!final and sample == null and (candidate or rest.len == 0))
        return if (layout.headerFits(header.bytes, sep.bytes, columns)) .wait else .fallback;
    const cached = if (sample != null and cache != null) cache.?.get(start, columns) else null;
    var sizing = if (cached) |entry| entry.sizing else blk: {
        if (@import("builtin").is_test and sample != null and cache != null) cache.?.scores += 1;
        break :blk makePlan(header.bytes, sep.bytes, if (sample) |r| r.bytes else null, columns) orelse return .fallback;
    };
    if (sample) |first| {
        var count: usize = if (cached) |entry| entry.count else 3;
        var tail = if (cached) |entry| bytes[entry.used..] else rest[first.used..];
        defer if (cache) |c| {
            c.entry = .{ .start = start, .sizing = sizing, .used = bytes.len - tail.len, .count = count };
        };
        while (true) {
            if (tail.len != 0 and tail[0] != '|') break;
            switch (boundedLine(tail, final)) {
                .partial => {
                    // Bound live redraws by source and padded size. Completed
                    // tables can use every row, regardless of table length.
                    if (bytes.len >= scan.max_preview_bytes or count * columns >= max_row_source_bytes) break;
                    const used = bytes.len - tail.len;
                    return .{ .preview = .{ .plan = sizing.result(), .lines = bytes[0..used], .count = count, .partial = tail } };
                },
                .too_long => break,
                .ready => |row| {
                    if (row.used == 0 or !sizing.include(row.bytes)) break;
                    count += 1;
                    tail = tail[row.used..];
                },
            }
        }
    }
    s.layout = sizing.result();
    s.layout_stage = .header;
    return .ready;
}

// A shrink in the middle of an acknowledged logical line must neither clip
// its old rows nor regenerate them at a different cell layout. Wrap the
// remaining renderer-owned bytes, replaying only SGR (never earlier glyphs).
fn styledPart(a: std.mem.Allocator, row: []const u8, start: usize, end: usize, ansi: bool) ![]const u8 {
    var part: std.ArrayList(u8) = .empty;
    errdefer part.deinit(a);
    var i: usize = 0;
    while (i < start) {
        const esc = std.mem.indexOfScalarPos(u8, row[0..start], i, 27) orelse break;
        const m = std.mem.indexOfScalarPos(u8, row[0..start], esc, 'm') orelse return error.MarkdownRenderLimit;
        try part.appendSlice(a, row[esc .. m + 1]);
        i = m + 1;
    }
    try part.appendSlice(a, row[start..end]);
    if (ansi and end != row.len) try part.appendSlice(a, @import("theme.zig").reset);
    return try part.toOwnedSlice(a);
}

// Transfer whole page rows without copying; split only old, partially
// acknowledged layouts that no longer fit today's geometry.
fn appendTableLine(sink: *Sink, s: *scan.State, page: layout.Page, start: usize, end: usize) !bool {
    const a = sink.a;
    defer page.deinit(a);
    if (s.layout_part >= page.total) return error.MarkdownRenderLimit;
    for (page.lines) |*entry| {
        const line = entry.*;
        var i: usize = 0;
        var col: usize = 0;
        while (col < s.layout_cell and i < line.len) {
            const cluster = text.nextStyledCluster(line, i, col);
            col += cluster.width;
            i = cluster.end;
        }
        if (col != s.layout_cell) return error.MarkdownRenderLimit;
        while (true) {
            if (sink.max_rows) |n| if (sink.rows.items.len >= n) return false;
            const from = i;
            var cells: usize = 0;
            while (i < line.len) {
                const cluster = text.nextStyledCluster(line, i, col + cells);
                if (cluster.width > sink.writer.columns - cells) break;
                cells += cluster.width;
                i = cluster.end;
            }
            // A single old cluster may be wider than the entire new terminal.
            // Retain it until space is available; never clip/replace its bytes.
            if (i == from and i < line.len) return error.TableClusterTooWide;
            col += cells;
            const whole = from == 0 and i == line.len;
            try sink.rows.ensureUnusedCapacity(a, 1);
            const printed = if (whole) line else try styledPart(a, line, from, i, sink.writer.ansi);
            errdefer if (!whole) a.free(printed);
            if (sink.writer.budget) |b| {
                try b.step(printed.len);
                if (b.lines >= b.max_lines or printed.len > b.max_bytes -| b.bytes) return error.MarkdownRenderLimit;
                b.bytes += printed.len;
                b.lines += 1;
            }
            if (whole) entry.* = "";
            s.layout_cell = if (i == line.len) 0 else @intCast(col);
            if (i == line.len) s.layout_part += 1;
            const done = s.layout_part == page.total;
            if (done) {
                s.layout_part = 0;
                s.layout_stage = switch (s.layout_stage) {
                    .header => .separator,
                    .separator => .body,
                    .body, .ruled_body => .ruled_body,
                };
            }
            // A mutable page uses the preceding proof, never its trial plan or
            // physical-fragment progress. The next build starts at the header.
            if (!sink.preview) sink.seed = .{ .end = if (done) end else start, .state = s.* };
            sink.rows.appendAssumeCapacity(.{ .text = printed, .start = if (sink.preview) sink.seed.end else start, .end = sink.seed.end, .checkpoint = sink.seed.state, .complete = !sink.preview, .soft_wrap = false, .cells = cells });
            if (done) return true;
            if (i == line.len) break;
        }
    }
    return false; // More physical rows remain on the next page.
}

fn literalPreview(sink: *Sink, bytes: []const u8, start: usize) !usize {
    sink.preview = true;
    sink.literal_preview = true;
    const writer = sink.writer;
    if (!std.meta.eql(writer.style, output.Style{})) try writer.setStyle(.{});
    return writer.emitSourcedBounded(bytes, start, start + bytes.len, true, scan.max_preview_bytes, if (sink.max_rows) |n| n -| sink.rows.items.len else std.math.maxInt(usize));
}

// This bounded prefix is one mutable display operation, not a series of
// yield/ACK pages. Reserve space for later logical lines on a tiny page so a
// wrapped header (or an inter-row rule alone) cannot hide arriving body text.
fn alignedPreview(sink: *Sink, preview: TablePreview, start: usize, bytes: usize) !usize {
    sink.preview = true;
    sink.previous_origin_end = null;
    const writer = sink.writer;
    var lines = std.mem.tokenizeScalar(u8, preview.lines, '\n');
    for (0..preview.count) |i| {
        const line = lines.next().?;
        const later = preview.count - i - 1 + @intFromBool(preview.partial.len != 0);
        const take = (sink.max_rows.? - sink.rows.items.len) -| later;
        if (take == 0) continue;
        const kind: @import("table_plan.zig").Kind = switch (i) {
            0 => .header,
            1 => .separator,
            2 => .body,
            else => .ruled_body,
        };
        const skip: usize = @intFromBool(kind == .ruled_body and take == 1);
        const page = try layout.rowPage(sink.a, preview.plan, line, kind, writer.ansi, writer.base, skip, take) orelse return error.MarkdownRenderLimit;
        var s: scan.State = .{ .layout = preview.plan, .layout_stage = kind, .layout_part = @intCast(skip) };
        _ = try appendTableLine(sink, &s, page, start, start);
    }
    const complete = bytes - preview.partial.len;
    return complete + try literalPreview(sink, preview.partial, start + complete);
}

fn renderImpl(a: std.mem.Allocator, source: []const u8, base: usize, state: scan.State, final: bool, columns: usize, ansi: bool, tone: output.Tone, quantum: usize, max_rows: ?usize, cache: ?*TablePlanCache) !Result {
    var budget: output.Budget = .{};
    var writer: output.Writer = .{ .a = a, .columns = std.math.clamp(columns, 1, 512), .ansi = ansi, .base = tone, .budget = if (max_rows != null) &budget else null };
    defer writer.deinit();
    var sink: Sink = .{ .a = a, .writer = &writer, .base = base, .seed = .{ .end = base, .state = state }, .max_rows = max_rows };
    defer sink.trace.deinit(a);
    errdefer {
        for (sink.rows.items) |row| a.free(row.text);
        sink.rows.deinit(a);
    }
    writer.sink = .{ .context = &sink, .onRow = Sink.onRow };
    var offset: usize = 0;
    var current = state;
    var inherited_table = state.layout.count != 0;
    var stopped = false;
    var preview_bytes: usize = 0;
    var waiting_table: ?usize = null;
    while (offset < source.len) {
        // Work quantum is a yield point, not a hard source cap. Finish one
        // physical row first; enforce a bounded pathological-row policy below.
        if ((if (max_rows) |n| sink.rows.items.len >= n else false) or (max_rows != null and offset >= @max(quantum, 1) and sink.rows.items.len != 0)) break;
        if (max_rows != null and base + offset - sink.seed.end > max_row_source_bytes) return error.MarkdownRenderLimit;
        if (current.at_line_start and current.fence_indent == 0 and current.fence == 0 and current.literal_table_end == 0) {
            switch (listLine(source[offset..], final)) {
                .item => {
                    if (current.list == .item) {
                        current.list = .gap;
                        // This empty row has no source glyph for onRow to
                        // look up in the trace. Supply its resume state directly.
                        sink.seed = .{ .end = base + offset, .state = current };
                        try writer.finish();
                        continue;
                    }
                    current.list = .item;
                },
                .indent => if (current.list == .item) {
                    current.list = .continuation_indent;
                },
                .other => current.list = .none,
                .partial => {
                    stopped = true;
                    preview_bytes = try literalPreview(&sink, source[offset..], base + offset);
                    break;
                },
            }
        }
        if (current.fence != 0) current.list = .none;
        // The first content token must checkpoint the transition to .item;
        // an ASCII run inherits the preceding indentation token's state.
        const in_continuation_indent = current.list == .continuation_indent;
        if (in_continuation_indent) switch (source[offset]) {
            ' ', '\t' => {},
            '\n' => current.list = .none,
            else => current.list = .item,
        };
        var wait_for_table = false;
        if (current.literal_table_end == 0 and current.at_line_start and current.fence_indent == 0 and current.fence == 0 and current.depth == 0 and current.table == .none and source[offset] == '|') {
            const rest = source[offset..];
            if (current.layout.count == 0) switch (prepare(rest, final, writer.columns, &current, base + offset, cache, layout.sizing)) {
                .preview => |preview| {
                    waiting_table = base + offset;
                    stopped = true;
                    preview_bytes = try alignedPreview(&sink, preview, base + offset, rest.len);
                    break;
                },
                .wait => wait_for_table = true,
                .ready => inherited_table = false,
                .fallback => {},
            };
            if (!wait_for_table and current.layout.count != 0) {
                const resumed = current.layout_part != 0 or current.layout_cell != 0;
                // After a shrink, only a partially acknowledged logical line
                // must use the wider plan. New lines can safely go literal.
                switch (boundedLine(rest, final)) {
                    .ready => |line| {
                        // After a bounded preview has drained or the window
                        // has grown, new rows can still use unclaimed space.
                        // A partially printed row must keep its original plan.
                        if (inherited_table and !resumed and (current.layout_stage == .body or current.layout_stage == .ruled_body)) {
                            var expanded = current.layout;
                            expanded.columns = @intCast(writer.columns);
                            if (layout.usedWidth(expanded) < writer.columns and layout.extend(&expanded, line.bytes)) current.layout = expanded;
                        }
                        const take = if (max_rows) |n| n - sink.rows.items.len else std.math.maxInt(usize);
                        if (try layout.rowPage(a, current.layout, line.bytes, current.layout_stage, ansi, tone, current.layout_part, take)) |physical| {
                            if (resumed or physical.widest <= writer.columns) {
                                const done = try appendTableLine(&sink, &current, physical, base + offset, base + offset + line.used);
                                sink.previous_origin_end = null;
                                if (!done) {
                                    preview_bytes = line.used; // Work, not consumed source.
                                    break;
                                }
                                offset += line.used;
                                continue;
                            }
                            physical.deinit(a);
                        }
                    },
                    .partial => wait_for_table = true,
                    .too_long => {},
                }
                if (!wait_for_table) {
                    if (resumed) return error.MarkdownRenderLimit;
                    if (current.layout_stage == .separator) current.table = .separator;
                    current.layout = .{};
                    current.layout_stage = .header;
                }
            }
        } else if (current.layout.count != 0) {
            current.layout = .{};
            current.layout_stage = .header;
        }
        const pending_ok = if (writer.cluster) |cluster|
            writer.pending.items.len == 1 and plain(writer.pending.items[0]) and cluster.width == 1 and !cluster.awaitZWJ
        else
            true;
        if (!current.at_line_start and !in_continuation_indent and current.fence == 0 and current.depth == 0 and current.table == .none and !current.heading and !current.quote and !current.escaped and current.literal_until == 0 and pending_ok) {
            const pending_width: usize = if (writer.cluster != null) 1 else 0;
            // Stay within one physical row so no row callback observes future checkpoints.
            var cap = @min(source.len - offset, writer.columns -| writer.col -| pending_width);
            if (max_rows != null and sink.rows.items.len != 0) cap = @min(cap, @max(quantum, 1) -| offset);
            if (max_rows != null) cap = @min(cap, max_row_source_bytes -| (base + offset - sink.seed.end));
            var n: usize = 0;
            while (n < cap and plain(source[offset + n])) : (n += 1) {}
            if (n >= 2) {
                try sink.emitAscii(source[offset .. offset + n], base + offset);
                offset += n;
                continue;
            }
        }
        switch (if (wait_for_table) scan.Step.need_more else scan.next(source, base, offset, current, final)) {
            .need_more => {
                // The markup is undecided, not the text. Paint the sanitized
                // suffix in the mutable tail without adding scanner checkpoints.
                // Even width-wrapped preview rows must be reparsed, not retired.
                if (wait_for_table) waiting_table = base + offset;
                stopped = true;
                preview_bytes = try literalPreview(&sink, source[offset..], base + offset);
                break;
            },
            .end => break,
            .token => |token| {
                if (token.end <= base + offset or token.end > base + source.len) return error.MarkdownRenderLimit;
                try sink.trace.append(a, .{ .token = .{ .end = token.end, .state = token.after } });
                current = token.after;
                offset = token.end - base;
                if (token.text.len != 0) {
                    if (!std.meta.eql(writer.style, token.style)) try writer.setStyle(token.style);
                    try writer.emitSourced(token.text, token.start, token.end, token.exact);
                    if (max_rows != null and writer.cluster != null and !writer.pending_origin_synthetic and
                        writer.pending_origin_end - writer.pending_origin_start > max_cluster_source_bytes)
                        return error.MarkdownRenderLimit;
                }
                if (max_rows != null and base + offset - sink.seed.end > max_row_source_bytes) return error.MarkdownRenderLimit;
            },
        }
    }
    const work = offset + preview_bytes;
    const eof = final and !stopped and offset == source.len;
    const full = if (max_rows) |n| sink.rows.items.len >= n else false;
    if (writer.hasContent() and !full) {
        sink.preview = !eof;
        try writer.finish();
    } else if (full and (sink.overflow or writer.hasContent() or !eof)) {
        // The staged next cluster belongs to the next build, never this frame.
        offset = sink.seed.end - base;
    }
    var metadata: ?Checkpoint = null;
    if (sink.rows.items.len == 0 and offset != 0 and eof) metadata = .{ .end = base + offset, .state = current };
    return .{ .rows = try sink.rows.toOwnedSlice(a), .consumed = offset, .work = work, .metadata = metadata, .waiting_table = waiting_table };
}
