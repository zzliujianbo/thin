//! Bounded incremental lightweight Markdown body with ACK-owned checkpoints.
const std = @import("std");
const scanner = @import("whitelist.zig");
const engine = @import("whitelist_render.zig");
const display = @import("../util/display_text.zig");
const Decoder = @import("../util/stream_text.zig").Decoder;
const Allocator = std.mem.Allocator;
pub const Row = engine.Row;
pub const Limit = enum { none, window, rows, memory, refs, ambiguity, containers, geometry };
pub const Stats = struct { renders: usize = 0, window_bytes: usize = 0, retired_bytes: usize = 0, rows_rendered: usize = 0, max_window_bytes: usize = 0, frozen_rows: usize = 0 };

pub const Body = struct {
    a: Allocator,
    columns: usize,
    source: std.ArrayList(u8) = .empty,
    head: usize = 0, // source.items[head] corresponds to absolute offset base.
    base: usize = 0,
    // While the reply may still turn into a tool preamble, advance the
    // parser normally but keep its source until classification.
    reversible: bool = false,
    state: scanner.State = .{},
    decoder: Decoder = .{},
    finished: bool = false,
    pinned: bool = false,
    limit: Limit = .none,
    max_window_bytes: usize = 4096,
    max_rows: usize = 65536,
    stats: Stats = .{},
    arena: std.heap.ArenaAllocator,
    rows: []Row = &.{},
    metadata: ?engine.Checkpoint = null,
    waiting_table: ?usize = null,
    table_plan_cache: engine.TablePlanCache = .{},
    consumed: usize = 0,
    valid: bool = false,
    dirty: bool = false,

    pub fn create(a: Allocator, columns: usize) !*Body {
        const self = try a.create(Body);
        self.* = .{ .a = a, .columns = std.math.clamp(columns, 1, 512), .arena = std.heap.ArenaAllocator.init(a) };
        return self;
    }
    pub fn destroy(self: *Body) void {
        const a = self.a;
        self.source.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }
    pub fn liveSource(self: *const Body) []const u8 {
        return self.source.items[self.head..];
    }
    pub fn windowBytes(self: *const Body) usize {
        return self.liveSource().len;
    }
    pub fn pendingBytes(self: *const Body) usize {
        return self.windowBytes() -| if (self.valid) self.consumed else 0;
    }
    pub fn acceptedSourceEnd(self: *const Body) usize {
        return self.base + self.windowBytes() + @intFromBool(self.decoder.held_cr);
    }
    pub fn committedSourceEnd(self: *const Body) usize {
        return self.base;
    }
    pub fn visibleSourceEnd(self: *const Body) usize {
        return self.visibleSourceEndForRows(self.rows.len);
    }
    pub fn visibleSourceEndForRows(self: *const Body, count: usize) usize {
        if (!self.pinned or count == 0 or self.rows.len == 0) return self.base;
        return @max(self.base, self.rows[@min(count, self.rows.len) - 1].end);
    }
    pub fn hasMetadataProgress(self: *const Body) bool {
        return self.pinned and self.rows.len == 0 and self.metadata != null and self.metadata.?.end > self.base;
    }
    pub fn isDrained(self: *const Body) bool {
        return self.finished and self.limit == .none and self.windowBytes() == 0 and self.decoder.carry_len == 0 and !self.decoder.held_cr;
    }
    pub fn columnCount(self: *const Body) usize {
        return self.columns;
    }
    pub fn visibleRows(self: *const Body) []const Row {
        return if (self.valid) self.rows else &.{};
    }
    pub fn releasePin(self: *Body) void {
        self.pinned = false;
        if (self.dirty) self.valid = false;
    }
    pub fn releaseDrainedRender(self: *Body) void {
        if (self.pinned or !self.isDrained()) return;
        self.rows = &.{};
        self.metadata = null;
        self.consumed = 0;
        self.valid = false;
        // A preview can have retained many parser pages. The settled
        // transcript never needs their source allocation again.
        if (!self.reversible) self.source.clearAndFree(self.a);
        _ = self.arena.reset(.free_all);
    }
    pub fn abort(self: *Body) void {
        self.pinned = false;
        self.valid = false;
    }
    pub fn resize(self: *Body, columns: usize) void {
        const n = std.math.clamp(columns, 1, 512);
        if (n != self.columns) {
            self.columns = n;
            if (self.limit == .geometry) self.limit = .none;
            self.abort();
        }
    }
    const Buffer = struct {
        a: Allocator,
        bytes: std.ArrayList(u8) = .empty,
        fn emit(self: *@This(), bytes: []const u8) anyerror!void {
            try self.bytes.appendSlice(self.a, bytes);
        }
    };
    fn appendDecoded(self: *Body, bytes: []const u8) !void {
        if (self.reversible) return self.source.appendSlice(self.a, bytes);
        const live = self.windowBytes();
        // Only move a suffix when the tail is full and retired bytes pay for
        // the copy. Otherwise use ArrayList's ordinary geometric growth.
        const fits_after_compaction = bytes.len <= self.source.capacity - live;
        if (bytes.len <= self.source.unusedCapacitySlice().len) {
            self.source.appendSliceAssumeCapacity(bytes);
            return;
        }
        if (self.head < live or !fits_after_compaction) {
            if (self.source.appendSlice(self.a, bytes)) |_| return else |err| {
                if (!fits_after_compaction) return err;
            }
        }
        // If growth failed, the retired prefix may still fit this append.
        std.mem.copyForwards(u8, self.source.items[0..live], self.liveSource());
        self.source.items.len = live;
        self.head = 0;
        self.source.appendSliceAssumeCapacity(bytes);
    }
    pub fn append(self: *Body, raw: []const u8) !void {
        if (self.finished) return;
        // Printable ASCII is already sanitized unless the preceding chunk
        // left a split codepoint or CR for the decoder to resolve.
        if (!self.decoder.held_cr and self.decoder.carry_len == 0 and display.printableEnd(raw, 0, raw.len) == raw.len) {
            try self.appendDecoded(raw);
        } else try self.decode(raw);
        if (self.pinned) self.dirty = true else self.valid = false;
    }
    pub fn finish(self: *Body) !void {
        if (self.finished) return;
        if (self.decoder.held_cr or self.decoder.carry_len != 0) try self.decode(null);
        self.finished = true;
        if (self.pinned) self.dirty = true else self.valid = false;
    }
    fn decode(self: *Body, raw: ?[]const u8) !void {
        // Stage both changes before publication. Short deltas fit on the
        // stack and larger expansions spill into the original allocator.
        var next = self.decoder;
        var scratch: [512]u8 = undefined;
        var temp = std.heap.BufferFirstAllocator.init(&scratch, self.a);
        var buf: Buffer = .{ .a = temp.allocator() };
        defer buf.bytes.deinit(buf.a);
        if (raw) |bytes| try next.feed(bytes, &buf, Buffer.emit) else try next.finish(&buf, Buffer.emit);
        try self.appendDecoded(buf.bytes.items);
        self.decoder = next;
    }
    pub fn build(self: *Body) !void {
        if (self.pinned) return;
        if (!self.valid) {
            self.rows = &.{};
            self.metadata = null;
            self.waiting_table = null;
            self.consumed = 0;
            if (!self.arena.reset(.retain_capacity)) {
                self.limit = .memory;
                return error.OutOfMemory;
            }
            const result = engine.renderWithPlanCache(self.arena.allocator(), self.liveSource(), self.base, self.state, self.finished, self.columns, true, .normal, self.max_window_bytes, self.max_rows, &self.table_plan_cache) catch |err| {
                self.limit = switch (err) {
                    error.OutOfMemory => .memory,
                    error.TableClusterTooWide => .geometry,
                    else => .window,
                };
                return err;
            };
            self.rows = result.rows;
            self.metadata = result.metadata;
            self.waiting_table = result.waiting_table;
            self.consumed = result.consumed;
            self.stats.renders += 1;
            self.stats.window_bytes += result.work;
            self.stats.max_window_bytes = @max(self.stats.max_window_bytes, result.work);
            self.stats.rows_rendered += result.rows.len;
            self.valid = true;
            self.dirty = false;
        }
        self.pinned = true;
    }
    pub fn releaseLimit(self: *Body, wanted: usize) usize {
        if (!self.pinned) return 0;
        var n: usize = 0;
        for (self.rows[0..@min(wanted, self.rows.len)]) |row| {
            if (!row.complete) break;
            // A list separator or a table fragment can be delivered before
            // any bytes of the next source line. Its checkpoint skips that row.
            if (row.end <= self.base and row.checkpoint.list != .gap and row.checkpoint.layout_part == 0 and row.checkpoint.layout_cell == 0) break;
            n += 1;
        }
        return n;
    }
    /// Choose a representation, not a delivery watermark. A preceding stable
    /// prefix must first retire through its normal fresh frame. No preview
    /// checkpoint is used, and a held CR is not part of the decoded window.
    pub fn abandonWaitingTable(self: *Body) bool {
        if (!self.pinned or self.waiting_table != self.base) return false;
        // A confirmed table can drain its aligned rows under pressure. An
        // undecided header or partial row still needs the literal fallback.
        self.state = if (self.table_plan_cache.previewPlan(self.base, self.columns)) |plan|
            .{ .layout = plan }
        else
            .{ .literal_table_end = self.base + self.windowBytes() };
        self.abort();
        return true;
    }
    pub fn releaseAboveTail(self: *Body, mutable_rows: usize) usize {
        const surplus = self.rows.len -| mutable_rows;
        // A complete budget-limited page (even the prose before a table)
        // can be smaller than the mutable tail. Without releasing it the next
        // draw would rebuild this same page. An undecided preview never qualifies.
        if (surplus == 0 and self.rows.len != 0 and self.pendingBytes() != 0 and self.rows[self.rows.len - 1].complete)
            return self.releaseLimit(self.rows.len);
        return self.releaseLimit(surplus);
    }
    /// Re-render the complete answer at the current width. Only this pass
    /// may write permanent rows. A short reply can reuse its existing layout.
    pub fn settlePreview(self: *Body) bool {
        if (!self.reversible) return false;
        self.reversible = false;
        if (self.head == 0 and self.stats.frozen_rows == 0) return false;
        self.abort();
        self.head = 0;
        self.base = 0;
        self.state = .{};
        self.table_plan_cache = .{};
        return true;
    }

    pub fn commit(self: *Body, count: usize) !usize {
        if (!self.pinned) return 0;
        var cp: ?engine.Checkpoint = null;
        var n: usize = 0;
        if (count == 0 and self.hasMetadataProgress()) cp = self.metadata else {
            n = self.releaseLimit(count);
            if (n != 0) cp = .{ .end = self.rows[n - 1].end, .state = self.rows[n - 1].checkpoint };
        }
        if (cp) |checkpoint| {
            const cut = checkpoint.end - self.base;
            self.head += cut;
            if (!self.reversible and self.head == self.source.items.len) {
                self.source.items.len = 0;
                self.head = 0;
            }
            self.base = checkpoint.end;
            self.state = checkpoint.state;
            self.stats.retired_bytes += cut;
            self.stats.frozen_rows += n;
        }
        self.pinned = false;
        self.valid = false;
        return n;
    }
};
