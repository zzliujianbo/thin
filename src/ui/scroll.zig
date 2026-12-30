//! Primary-screen transcript browsing. Keep acknowledged history separate
//! from reversible stream pages, which may be withdrawn or replaced at EOF.
const std = @import("std");
const text = @import("text.zig");
const renderer = @import("frame_renderer.zig");
const terminal = @import("terminal.zig");
const tail_frame = @import("tail_frame.zig");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rows = []const []const u8;

// Bound both long single lines and many short rows. Evict from the front
// without shifting the entire transcript on every appended row.
const Buffer = struct {
    rows: std.ArrayList([]const u8) = .empty,
    pending: usize = 0,
    first: usize = 0,
    bytes: usize = 0,
    dropped: usize = 0,

    fn count(self: *const Buffer) usize {
        return self.rows.items.len - self.first - self.pending;
    }

    fn get(self: *const Buffer, index: usize) []const u8 {
        return self.rows.items[self.first + index];
    }

    fn deinit(self: *Buffer, a: Allocator) void {
        for (self.rows.items[self.first..]) |row| a.free(row);
        self.rows.deinit(a);
        self.* = .{};
    }

    fn discard(self: *Buffer, a: Allocator) void {
        while (self.pending != 0) : (self.pending -= 1) a.free(self.rows.pop().?);
    }

    // Allocate before the frame goes on the wire. An incomplete frame can
    // be discarded without publishing (or losing) any history.
    fn stage(self: *Buffer, a: Allocator, rows: Rows) !void {
        try self.rows.ensureUnusedCapacity(a, rows.len);
        for (rows) |row| {
            self.rows.appendAssumeCapacity(try a.dupe(u8, row));
            self.pending += 1;
        }
    }

    fn publish(self: *Buffer, a: Allocator, reset: bool) void {
        if (reset) {
            while (self.count() != 0) {
                a.free(self.get(0));
                self.first += 1;
            }
            self.bytes = 0;
            self.dropped = 0;
        }
        for (self.rows.items[self.rows.items.len - self.pending ..]) |row| self.bytes += row.len;
        self.pending = 0;
        while (self.count() > 20000 or self.bytes > 8 * 1024 * 1024) {
            const old = self.get(0);
            self.bytes -= old.len;
            a.free(old);
            self.first += 1;
            self.dropped += 1;
        }
        if (self.first >= 1024 and self.first >= self.count()) {
            const n = self.count();
            std.mem.copyForwards([]const u8, self.rows.items[0..n], self.rows.items[self.first..]);
            self.rows.items.len = n;
            self.first = 0;
        }
    }
};

const Track = struct {
    above: usize = 0,
    margin: usize = 0,
    height: usize = 0,
    first: usize = 0,
    last: usize = 0,
    thumb: usize = 0,
    position: usize = 0,

    fn at(self: Track, y: usize, offset: usize) usize {
        const distance = self.height - self.thumb;
        return self.first + (@min(distance, y -| offset) * (self.last - self.first) + distance / 2) / distance;
    }
};

pub const Frame = struct {
    committed: Rows = &.{},
    draft: ?Draft = null,
    track: Track = .{},
    repair: []const u8 = "",
    overlay_len: usize = 0,
    const Draft = struct { id: u64, generation: u64, index: usize, skipped: Rows, retiring: Rows };

    pub fn capture(self: *Frame, a: Allocator, bytes: []const u8, count: usize) !void {
        if (count == 0) return;
        const lines = try a.alloc([]const u8, count);
        var split: tail_frame.Rows = .{ .rest = try a.dupe(u8, bytes) };
        for (lines) |*line| line.* = split.next() orelse return error.InvalidTailFrame;
        self.committed = lines;
    }
};

pub const State = struct {
    history: Buffer = .{},
    preview: Buffer = .{},
    preview_id: u64 = 0,
    generation: u64 = 0,
    track: Track = .{},
    top: ?usize = null,
    drag: ?usize = null,
    repair: std.ArrayList(u8) = .empty,
    frame: Frame = .{},

    pub fn deinit(self: *State, a: Allocator) void {
        self.history.deinit(a);
        self.preview.deinit(a);
        self.repair.deinit(a);
        self.* = .{};
    }

    // Resize defers painting until the next real input. Keep the logical
    // range so the very first wheel event can supply that input. Reclaim
    // only a contiguous, unwrapped suffix above a fully reusable tail.
    pub fn resized(self: *State, before: terminal.Size, after: terminal.Size, whole_tail: bool) void {
        self.repair.clearRetainingCapacity();
        self.drag = null;
        const limit = if (whole_tail) @min(self.track.above, self.history.count()) else 0;
        self.track.above = 0;
        while (self.track.above < limit) {
            const row = self.history.get(self.history.count() - 1 - self.track.above);
            if (renderer.rowWidth(row) >= @min(before.columns, after.columns)) break;
            self.track.above += 1;
        }
    }

    pub fn retainedAbove(self: *const State, rows: usize, kept: usize) usize {
        return @min(self.track.above, rows -| kept);
    }

    pub fn follow(self: *State) void {
        self.top = null;
        self.drag = null;
    }

    pub fn move(self: *State, forward: bool, lines: usize) bool {
        const t = self.track;
        if (t.height == 0) return false;
        const old = self.top orelse t.last;
        const next = if (forward) @min(t.last, old +| lines) else @max(t.first, old -| lines);
        self.top = if (next == t.last) null else next;
        return next != old;
    }

    pub fn mouse(self: *State, event: input.Mouse, columns: usize) bool {
        const t = self.track;
        if (event.release) {
            self.drag = null;
            return false;
        }
        if (t.height == 0) return false;
        const y = event.row - 1 -| t.margin;
        switch (event.button) {
            64, 65 => return self.move(event.button == 65, 3),
            0 => {
                if (event.column != columns or event.row <= t.margin or y >= t.height) return false;
                self.drag = if (y >= t.position and y < t.position + t.thumb) y - t.position else t.thumb / 2;
                if (y >= t.position and y < t.position + t.thumb) return false;
            },
            32 => if (self.drag == null) return false,
            else => return false,
        }
        const next = t.at(y, self.drag.?);
        self.top = if (next == t.last) null else next;
        return true;
    }

    pub fn prepare(self: *State, a: Allocator) !void {
        self.history.discard(a);
        self.preview.discard(a);
        try self.history.stage(a, self.frame.committed);
        if (self.frame.draft) |draft| try self.preview.stage(a, draft.retiring);
    }

    pub fn finish(self: *State, a: Allocator) void {
        self.history.publish(a, false);
        if (self.frame.draft) |draft| {
            self.preview.publish(a, self.preview_id != draft.id or self.generation != draft.generation);
            self.preview_id = draft.id;
            self.generation = draft.generation;
        } else self.preview.deinit(a);
        self.track = self.frame.track;
        // A replacement can shrink the draft, and history eviction advances
        // the first row. Start the next scroll at the row actually painted.
        // Hidden tracks (menus, approvals) must preserve the reading position.
        if (self.track.height == 0) {
            self.drag = null;
        } else if (self.top) |top| {
            self.top = if (top >= self.track.last) null else @max(top, self.track.first);
        }
        self.repair.clearRetainingCapacity();
        self.repair.appendSliceAssumeCapacity(self.frame.repair);
    }

    fn committed(self: *const State, i: usize) []const u8 {
        const n = self.history.count();
        return if (i < n) self.history.get(i) else self.frame.committed[i - n];
    }

    const Window = struct {
        size: terminal.Size,
        end_row: usize,
        cursor_offset: usize,
        cursor_up: usize,
        tail_rows: usize,
        body_rows: usize,
        live: Rows,
        loans: usize,
    };

    fn line(self: *const State, n: usize, live: Rows, past: usize, prefix: usize) []const u8 {
        if (n < past) return self.committed(n);
        const j = n - past;
        const draft = self.frame.draft orelse return live[j];
        if (j < draft.index) return live[j];
        if (j < draft.index + prefix) return self.preview.get(j - draft.index);
        if (j < draft.index + prefix + draft.skipped.len) return draft.skipped[j - draft.index - prefix];
        return live[j - prefix - draft.skipped.len];
    }

    /// Cursor movement and the composer pulse do not disturb the reader.
    /// Compare both the normal body and the overlaid rows before omitting
    /// the repair/paint pair from a sparse frame.
    pub fn unchanged(self: *const State, next: tail_frame.Snapshot, old: tail_frame.Snapshot, composer_rows: usize) bool {
        if (self.frame.overlay_len == 0 or !std.mem.eql(u8, self.frame.repair, self.repair.items)) return false;
        if (!std.mem.eql(u8, next.cursor_suffix, old.cursor_suffix)) return false;
        const stop = next.rows.len -| composer_rows;
        for (next.rows[0..stop], old.rows[0..stop]) |new, prior| if (!std.mem.eql(u8, new, prior)) return false;
        return true;
    }

    // Called at the last painted row, before the composer's cursor suffix.
    // A synchronized repaint restores the underlying primary screen before
    // the next ordinary diff, so browsing never enters native scrollback.
    pub fn paint(self: *State, a: Allocator, scratch: Allocator, out: *Writer.Allocating, view: Window) !void {
        const size = view.size;
        const offset = view.cursor_offset;
        const past = self.history.count() + self.frame.committed.len;
        // The top of an inline TUI can be below the first physical row.
        // Never move onto the caller's shell or an unowned row after resize.
        const above = @min(past -| view.loans, (view.end_row + 1) -| view.tail_rows);
        const height = above + view.body_rows;
        const extent = above + view.tail_rows;
        const draft = self.frame.draft;
        const prefix = if (draft != null and draft.?.id == self.preview_id and draft.?.generation == self.generation) self.preview.count() else 0;
        const skipped = if (draft) |d| d.skipped.len else 0;
        const total = past + prefix + skipped + view.live.len;
        if (height < 2 or total <= height or extent <= height + view.cursor_up) return;
        const first = self.history.dropped;
        const last = first + total - height;
        const top = std.math.clamp(self.top orelse last, first, last);
        const thumb = std.math.clamp(height * height / total, 1, height - 1);
        const pos = (height - thumb) * (top - first) / (last - first);
        self.frame.track = .{ .above = above, .margin = view.end_row + 1 -| extent, .height = height, .first = first, .last = last, .thumb = thumb, .position = pos };

        const suffix = try scratch.dupe(u8, out.written()[offset..]);
        var restore: Writer.Allocating = .init(scratch);
        const browsing = self.top != null;
        // The parser's retained page can be shorter than the actual body.
        // Fill its leading rows from the frozen preview, never from stale
        // reports or a preceding task's last line.
        const fill = if (draft != null and prefix + skipped != 0)
            height -| (view.live.len - draft.?.index)
        else
            0;
        const repaint = if (browsing) height else fill;
        const start = if (repaint == 0) pos else 0;
        var split: tail_frame.Rows = .{ .rest = out.written()[0..offset] };
        const covered = try scratch.alloc(bool, height - start);
        // Save only the rows covered by the reader. For a live thumb we
        // restore its single column, skipping native full-width lines.
        try up(&restore.writer, extent - 1 - view.cursor_up - start);
        for (0..height) |i| {
            const original = if (i < above) self.committed(past - view.loans - above + i) else split.next() orelse return error.InvalidTailFrame;
            if (i < start) continue;
            // A double-width character may have wrapped with one spare
            // cell. Writing that cell inserts a space into copied prose.
            covered[i - start] = i < repaint or renderer.rowWidth(original) < size.chromeColumns();
            if (i < repaint) {
                try paintLine(&restore.writer, original, size.columns);
            } else if (i >= pos and covered[i - start]) {
                try restore.writer.print("\r\x1b[{d}C\x1b[K", .{size.chromeColumns()});
            }
            try restore.writer.writeAll("\r\x1b[B");
        }
        try down(&restore.writer, extent - 1 - view.cursor_up - height);
        out.shrinkRetainingCapacity(offset);
        const w = &out.writer;
        try up(w, extent - 1 - start);
        for (start..height) |i| {
            if (i < repaint) {
                const row = self.line(top - first + i, view.live, past, prefix);
                covered[i - start] = renderer.rowWidth(row) < size.chromeColumns();
                try paintLine(w, row, size.columns);
            }
            if (covered[i - start] and (browsing or i >= pos)) {
                try w.print("\r\x1b[{d}C", .{size.chromeColumns()});
                try w.writeAll(if (i >= pos and i < pos + thumb) "\x1b[48;5;245m\x1b[K" else "\x1b[48;5;237m\x1b[K");
                try w.writeAll("\x1b[0m");
            }
            try w.writeAll("\r\x1b[B");
        }
        try down(w, extent - 1 - height);
        self.frame.overlay_len = out.written().len - offset;
        try w.writeAll(suffix);
        try self.repair.ensureTotalCapacity(a, restore.written().len);
        self.frame.repair = restore.written();
    }
};

fn up(w: *Writer, count: usize) !void {
    try w.writeByte('\r');
    if (count != 0) try w.print("\x1b[{d}A", .{count});
}

fn down(w: *Writer, count: usize) !void {
    if (count != 0) try w.print("\x1b[{d}B", .{count});
    try w.writeByte('\r');
}

// Older rows can have been rendered at a wider size. Clip at a complete
// styled cluster and never allow a wrap to displace the pinned footer.
fn paintLine(w: *Writer, row: []const u8, columns: usize) !void {
    try w.writeAll("\r\x1b[0m\x1b[K");
    // A user card starts with SGR followed by erase-to-end. Count cells
    // only inside the styled segments, just like frame_renderer.rowWidth.
    var parts = std.mem.splitSequence(u8, row, "\x1b[K");
    var cells: usize = 0;
    var first = true;
    while (parts.next()) |part| {
        if (!first) try w.writeAll("\x1b[K");
        first = false;
        var at: usize = 0;
        while (at < part.len) {
            const cluster = text.nextStyledCluster(part, at, cells);
            if (cells + cluster.width > columns) break;
            cells += cluster.width;
            at = cluster.end;
        }
        try w.writeAll(part[0..at]);
        if (at != part.len) break;
    }
    try w.writeAll("\x1b[0m");
}
