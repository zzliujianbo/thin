//! One bounded plan per conversation. Only the runtime owner may replace it.
//! Renderers copy a snapshot so they never borrow from a running tool.
const std = @import("std");
pub const max_items = 16;
pub const max_bytes = 192;
pub const Status = enum { pending, in_progress, completed, blocked };
pub const Item = struct { content: []const u8, status: Status };
pub const Items = [max_items]Item;

/// A review is scoped to a request, including its exact retries. It never
/// starts a round or turns a tool receipt into a claim of completion.
pub const Review = struct {
    planned: bool = false,
    batches: u8 = 0,
    calls: u8 = 0,
    sent: ?Cue = null,
    first_path: ?u64 = null,
    multiple_files: bool = false,
    delegated: bool = false,
    child_report: bool = false,
    tested: bool = false,
    failure: bool = false,
    // Retain only fingerprints. An unrelated passing command cannot clear a
    // failed check. This bounded history is advisory, never an execution gate.
    failed_checks: [@import("protocol.zig").BatchProgress.max_commands]u64 = @splat(0),
    failed_count: u8 = 0,

    pub const Cue = enum {
        start,
        update,
        finish,
        failure,
        child,
        scope,

        pub fn text(self: Cue) []const u8 {
            return switch (self) {
                .start => "Todo review. Work has expanded without a Todo update for this request. If it now has three or more stages and substantial work remains, start a short list unless the user declined.",
                .update => "Todo review. Before changing steps, call todo_write FIRST with the full list. Mark verified work completed, unresolved dependencies blocked and the next step in_progress. Skip unchanged lists.",
                .finish => "Todo review. One step is still open. If verified, mark it completed now with todo_write. Otherwise continue it or record a blocker. Preserve unresolved steps.",
                .failure => "Todo review. A tool or check failed. Keep affected steps open or blocked. Correct any premature completion and record verified progress on other steps with todo_write.",
                .child => "Todo review. A child report arrived. Verify its findings and use todo_write for changed steps or blockers before moving on.",
                .scope => "Todo review. The user supplied new input. If the scope changed, merge new work into the current list, drop withdrawn steps and keep valid progress. Respect requests to stop or skip planning.",
            };
        }

        // Use positions only. Item text can include untrusted project data.
        pub fn checkpoint(self: Cue, list: *const List, buf: []u8) []const u8 {
            if (self != .update and self != .finish) return self.text();
            for (list.rows[0..list.len], 1..) |row, i| {
                if (row.status == .in_progress)
                    return std.fmt.bufPrint(buf, "{s} {d}/{d} completed. Step {d} is in_progress.", .{ self.text(), list.completed(), list.len, i }) catch self.text();
            }
            return std.fmt.bufPrint(buf, "{s} {d}/{d} completed. No step is in_progress.", .{ self.text(), list.completed(), list.len }) catch self.text();
        }
    };

    pub fn edited(self: *Review, path: []const u8) void {
        const id = std.hash.Wyhash.hash(0, path);
        if (self.first_path) |first| self.multiple_files = self.multiple_files or first != id;
        self.first_path = id;
    }

    pub fn checked(self: *Review, command: []const u8, ok: bool) void {
        self.tested = true;
        const id = std.hash.Wyhash.hash(0, command);
        if (!ok) self.failure = true;
        if (std.mem.indexOfScalar(u64, self.failed_checks[0..self.failed_count], id)) |index| {
            if (ok) {
                self.failed_count -= 1;
                self.failed_checks[index] = self.failed_checks[self.failed_count];
            }
        } else if (!ok and self.failed_count < self.failed_checks.len) {
            self.failed_checks[self.failed_count] = id;
            self.failed_count += 1;
        }
    }

    pub fn replaced(self: *Review, list: *const List) void {
        self.* = .{
            .planned = true,
            .failed_checks = self.failed_checks,
            .failed_count = self.failed_count,
            .failure = (self.failure or self.failed_count != 0) and list.completed() == list.len,
        };
    }

    pub fn worked(self: *Review, calls: u8) void {
        if (calls == 0) return;
        self.batches +|= 1;
        self.calls +|= calls;
    }

    pub fn delivered(self: *Review, cue: Cue) void {
        self.sent = cue;
        self.failure = false;
        self.child_report = false;
        self.tested = false;
        self.first_path = null;
        self.batches = 0;
    }

    pub fn due(self: Review, list: *const List) ?Cue {
        if (!self.planned) {
            if (self.sent != null) return null;
            const expanded = self.multiple_files or (self.delegated and (self.calls != 0 or self.child_report));
            return if (expanded or self.batches >= 4 or (self.batches >= 2 and self.calls >= 5)) .start else null;
        }
        if (self.failure or (self.tested and self.failed_count != 0)) return .failure;
        if (self.child_report) return .child;
        const open = list.open();
        if (open == 0 or self.batches == 0) return null;
        // The first batch after a write may already finish a step, even if
        // it only read a file. Space out further reviews of the same list.
        if (self.sent != null and self.batches < 2 and !self.tested) return null;
        if (self.failed_count != 0) return .failure;
        return if (open == 1) .finish else .update;
    }
};

pub fn validate(items: []const Item) !void {
    if (items.len > max_items) return error.TooManyTodos;
    var active = false;
    for (items) |item| {
        const s = item.content;
        if (s.len > max_bytes or std.mem.trim(u8, s, " ").len == 0) return error.InvalidTodoContent;
        const utf8 = std.unicode.Utf8View.init(s) catch return error.InvalidTodoContent;
        var iter = utf8.iterator();
        while (iter.nextCodepoint()) |c| switch (c) {
            0...31, 127...159, 0x2028...0x202e, 0x2066...0x2069 => return error.InvalidTodoContent,
            else => {},
        };
        if (item.status == .in_progress) {
            if (active) return error.MultipleActiveTodos;
            active = true;
        }
    }
}

pub const List = struct {
    const Row = struct {
        bytes: [max_bytes]u8 = @splat(0),
        len: u8 = 0,
        status: Status = .pending,

        pub fn text(self: *const Row) []const u8 {
            return self.bytes[0..self.len];
        }
    };
    rows: [max_items]Row = @splat(.{}),
    len: u8 = 0,

    pub fn from(items: []const Item) !List {
        try validate(items);
        var list: List = .{ .len = @intCast(items.len) };
        for (items, 0..) |item, i| {
            const row = &list.rows[i];
            row.len = @intCast(item.content.len);
            row.status = item.status;
            @memcpy(row.bytes[0..row.len], item.content);
        }
        return list;
    }

    pub fn entries(self: *const List, buf: *Items) []const Item {
        for (self.rows[0..self.len], 0..) |*row, i| buf[i] = .{ .status = row.status, .content = row.text() };
        return buf[0..self.len];
    }

    pub fn open(self: *const List) usize {
        var n: usize = 0;
        for (self.rows[0..self.len]) |row| n += @intFromBool(row.status == .pending or row.status == .in_progress);
        return n;
    }

    /// Apply stricter quality checks to new submissions only. Historical
    /// lists remain readable even when they contain duplicate descriptions.
    pub fn validateUpdate(self: *const List) !void {
        for (self.rows[0..self.len], 0..) |*row, i| {
            for (self.rows[0..i]) |*prior| {
                if (std.mem.eql(u8, std.mem.trim(u8, row.text(), " "), std.mem.trim(u8, prior.text(), " "))) return error.DuplicateTodoContent;
            }
        }
    }

    pub fn completed(self: *const List) usize {
        var n: usize = 0;
        for (self.rows[0..self.len]) |row| n += @intFromBool(row.status == .completed);
        return n;
    }

    pub fn eql(self: *const List, other: *const List) bool {
        return self.len == other.len and std.mem.eql(u8, std.mem.sliceAsBytes(self.rows[0..self.len]), std.mem.sliceAsBytes(other.rows[0..other.len]));
    }
};

pub const Store = struct {
    mutex: std.Io.Mutex = .init,
    list: List = .{},
    refs: Items = undefined,

    pub fn snapshot(self: *Store, io: std.Io) List {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.list;
    }

    pub fn replace(self: *Store, io: std.Io, list: List) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.list = list;
    }

    /// Owner-only, between writes, for serialization and compaction.
    pub fn borrow(self: *Store) []const Item {
        return self.list.entries(&self.refs);
    }
};
