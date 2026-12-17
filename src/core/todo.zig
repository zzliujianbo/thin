//! One bounded plan per conversation. Only the runtime owner may replace it.
//! Renderers copy a snapshot so they never borrow from a running tool.
const std = @import("std");
pub const max_items = 16;
pub const max_bytes = 192;
pub const Status = enum { pending, in_progress, completed, blocked };
pub const Item = struct { content: []const u8, status: Status };
pub const Items = [max_items]Item;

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
