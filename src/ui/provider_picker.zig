//! Provider selection for login and logout. Only public names cross the UI.
const std = @import("std");
const text = @import("text.zig");
const Id = @import("../core/providers.zig").Id;

const Provider = @import("model_picker.zig").Provider;
pub const Choice = union(enum) {
    current,
    provider: Id,
    logout: []const u8,

    pub fn label(self: Choice) []const u8 {
        return switch (self) {
            .current => "Current endpoint",
            .provider => |id| id.label(),
            .logout => |name| name,
        };
    }
};
pub const Choices = struct {
    items: [Id.all.len + 1]Choice = undefined,
    // An asynchronous settings refresh can replace the projection between
    // drawing and Enter. Own the exact aliases the user chose from.
    aliases: []const []const u8 = &.{},
    sources: []const Provider.Source = &.{},
    current: ?usize = null,
    len: usize = 0,

    pub fn forLogout(a: std.mem.Allocator, providers: []const @import("model_picker.zig").Provider) !Choices {
        const aliases = try a.alloc([]const u8, providers.len);
        errdefer a.free(aliases);
        const sources = try a.alloc(Provider.Source, providers.len);
        errdefer a.free(sources);
        var count: usize = 0;
        errdefer for (aliases[0..count]) |name| a.free(name);
        for (providers) |provider| {
            if (!@import("../core/config.zig").validAlias(provider.name)) return error.InvalidProviderName;
            sources[count] = provider.source;
            aliases[count] = try a.dupe(u8, provider.name);
            count += 1;
        }
        return .{ .aliases = aliases, .sources = sources, .len = count };
    }

    pub fn deinit(self: *Choices, a: std.mem.Allocator) void {
        for (self.aliases) |alias| a.free(alias);
        a.free(self.aliases);
        a.free(self.sources);
        self.* = .{};
    }

    pub fn at(self: Choices, index: usize) Choice {
        if (self.aliases.len != 0) return .{ .logout = self.aliases[index] };
        return self.items[index];
    }
};
pub fn choices(include_current: bool) Choices {
    var result: Choices = .{};
    if (include_current) {
        result.items[0] = .current;
        result.len = 1;
    }
    for (Id.all) |id| {
        result.items[result.len] = .{ .provider = id };
        result.len += 1;
    }
    return result;
}

pub const Picker = struct {
    selected: usize = 0,
    generation: u64 = 1,

    pub fn move(self: *Picker, down: bool, count: usize) void {
        if (count == 0) return;
        self.selected = @min(self.selected, count - 1);
        self.selected = if (down) (self.selected + 1) % count else if (self.selected == 0) count - 1 else self.selected - 1;
        self.generation +%= 1;
    }
    pub fn clear(self: *Picker) void {
        self.generation +%= 1;
    }
};

pub const Rows = struct {
    checked_mask: u16 = 0,
    lines: []const []const u8,
    selected_line: ?usize = null,
    can_confirm: bool = false,
};

pub fn rows(a: std.mem.Allocator, picker: Picker, available: Choices, configured: u8, columns: usize, max_rows: usize) !Rows {
    return rowsWithStatus(a, picker, available, configured, columns, max_rows, &.{}, false);
}

pub fn rowsWithStatus(a: std.mem.Allocator, picker: Picker, available: Choices, configured: u8, columns: usize, max_rows: usize, providers: []const Provider, zh: bool) !Rows {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    if (max_rows == 0 or available.len == 0) return .{ .lines = try out.toOwnedSlice(a) };
    const selected = @min(picker.selected, available.len - 1);
    const count = @min(@min(max_rows, 10), available.len);
    const start = @min(selected -| (count / 2), available.len - count);
    var checked_mask: u16 = 0;
    for (start..start + count) |index| {
        const item = available.at(index);
        const saved = switch (item) {
            .current, .logout => false,
            .provider => |id| configured & (@as(u8, 1) << @intCast(@backingInt(id))) != 0,
        };
        if (saved) checked_mask |= @as(u16, 1) << @intCast(index - start);
        var source: Provider.Source = .unknown;
        var multiple = false;
        if (item == .logout) source = available.sources[index] else if (item == .provider and saved) {
            for (providers) |account| {
                if (account.service != item.provider) continue;
                if (source != .unknown and source != account.source) multiple = true;
                source = account.source;
            }
        }
        const info: []const u8 = if (multiple) (if (zh) "多种凭据" else "Multiple") else switch (source) {
            .unknown => "",
            .key => "API Key",
            .oauth => "OAuth",
            .environment => if (zh) "环境变量" else "Environment",
        };
        const current: []const u8 = if (available.current == index) (if (zh) "  当前" else "  Current") else "";
        const raw = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}", .{ if (selected == index) "> " else "  ", if (saved) "✓ " else "  ", item.label(), current, if (info.len == 0) "" else "  ", info });
        defer a.free(raw);
        try text.appendClippedRow(a, &out, raw, columns);
    }
    return .{
        .lines = try out.toOwnedSlice(a),
        .selected_line = if (count != 0) selected - start else null,
        .can_confirm = count != 0 and columns >= 4 and text.width(available.at(selected).label()) <= columns - 4,
        .checked_mask = checked_mask,
    };
}
