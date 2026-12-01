//! Shared bounded scanner-to-terminal writer bridge.
const std = @import("std");
const scan = @import("whitelist.zig");
const output = @import("markdown_writer.zig");
const layout = @import("table_layout.zig");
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
    if (max_rows == 0) return error.MarkdownRenderLimit;
    return renderImpl(a, source, base, state, final, columns, ansi, tone, quantum, max_rows);
}

/// Complete static rendering uses the same scanner without streaming budgets.
pub fn renderAll(a: std.mem.Allocator, source: []const u8, columns: usize, ansi: bool, tone: output.Tone) !Result {
    return renderImpl(a, source, 0, .{}, true, columns, ansi, tone, source.len, null);
}

fn plain(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == ' ';
}

const Line = union(enum) {
    ready: struct { bytes: []const u8, used: usize },
    partial,
    too_long,
};

fn boundedLine(bytes: []const u8, final: bool) Line {
    const prefix = bytes[0..@min(bytes.len, scan.max_table_line_bytes + 1)];
    if (std.mem.indexOfScalar(u8, prefix, '\n')) |lf| return .{ .ready = .{ .bytes = prefix[0..lf], .used = lf + 1 } };
    if (prefix.len > scan.max_table_line_bytes) return .too_long;
    return if (final) .{ .ready = .{ .bytes = prefix, .used = prefix.len } } else .partial;
}

// Only an unindented leading pipe opens a candidate. Let layout.plan decide
// cell boundaries (including pipes inside code). Never wait for the whole
// table: the first complete body line, a different block or EOF is enough.
fn prepare(bytes: []const u8, final: bool, columns: usize, s: *scan.State, comptime makePlan: @TypeOf(layout.plan)) enum { ready, fallback, wait } {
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
    const sample: ?[]const u8 = if (candidate) switch (boundedLine(rest, final)) {
        .ready => |r| r.bytes,
        .too_long => return .fallback,
        .partial => null,
    } else null;
    if (!final and sample == null and (candidate or rest.len == 0))
        return if (layout.headerFits(header.bytes, sep.bytes, columns)) .wait else .fallback;
    s.layout = makePlan(header.bytes, sep.bytes, sample, columns) orelse return .fallback;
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
            sink.seed = .{ .end = if (done) end else start, .state = s.* };
            sink.rows.appendAssumeCapacity(.{ .text = printed, .start = start, .end = sink.seed.end, .checkpoint = s.*, .complete = true, .soft_wrap = false, .cells = cells });
            if (done) return true;
            if (i == line.len) break;
        }
    }
    return false; // More physical rows remain on the next page.
}

fn renderImpl(a: std.mem.Allocator, source: []const u8, base: usize, state: scan.State, final: bool, columns: usize, ansi: bool, tone: output.Tone, quantum: usize, max_rows: ?usize) !Result {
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
    var stopped = false;
    var preview_bytes: usize = 0;
    var waiting_table: ?usize = null;
    while (offset < source.len) {
        // Work quantum is a yield point, not a hard source cap. Finish one
        // physical row first; enforce a bounded pathological-row policy below.
        if ((if (max_rows) |n| sink.rows.items.len >= n else false) or (max_rows != null and offset >= @max(quantum, 1) and sink.rows.items.len != 0)) break;
        if (max_rows != null and base + offset - sink.seed.end > max_row_source_bytes) return error.MarkdownRenderLimit;
        var wait_for_table = false;
        if (current.literal_table_end == 0 and current.at_line_start and current.fence_indent == 0 and current.fence == 0 and current.depth == 0 and current.table == .none and source[offset] == '|') {
            const rest = source[offset..];
            if (current.layout.count == 0)
                wait_for_table = prepare(rest, final, writer.columns, &current, layout.plan) == .wait;
            if (!wait_for_table and current.layout.count != 0) {
                const resumed = current.layout_part != 0 or current.layout_cell != 0;
                // After a shrink, only a partially acknowledged logical line
                // must use the wider plan. New lines can safely go literal.
                switch (boundedLine(rest, final)) {
                    .ready => |line| {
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
        if (!current.at_line_start and current.fence == 0 and current.depth == 0 and current.table == .none and !current.heading and !current.quote and !current.escaped and current.literal_until == 0 and pending_ok) {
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
                sink.preview = true;
                sink.literal_preview = true;
                if (!std.meta.eql(writer.style, output.Style{})) try writer.setStyle(.{});
                preview_bytes = try writer.emitSourcedBounded(source[offset..], base + offset, base + source.len, true, scan.max_preview_bytes, if (max_rows) |n| n -| sink.rows.items.len else std.math.maxInt(usize));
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
