//! Bounded searchable settings model choices. No custom identities or protocol routing.
const std = @import("std");
const cfg = @import("../core/config.zig");
const text = @import("text.zig");
const catalog = @import("settings_model_catalog.zig");
pub const Menu = @import("provider_picker.zig").Picker;
pub const Rows = @import("settings_menu.zig").Rows;
pub const Provider = @import("model_picker.zig").Provider;
pub const Choice = union(enum) { off, model: []const u8 };
pub const Fallback = enum {
    off,
    current_task,

    pub fn label(self: Fallback) []const u8 {
        return switch (self) {
            .off => "Off",
            .current_task => "Use current task model",
        };
    }
};
pub const max_name_bytes = catalog.max_name_bytes;
pub const Fingerprint = [32]u8;

pub fn count(fallback: Fallback, models: []const cfg.Model, providers: ?[]const Provider, query: []const u8) usize {
    return catalog.candidates(models, providers, query).count() + @intFromBool(catalog.matches(fallback.label(), query));
}
pub fn choice(fallback: Fallback, models: []const cfg.Model, providers: ?[]const Provider, query: []const u8, index: usize) ?Choice {
    const has_fallback = catalog.matches(fallback.label(), query);
    if (has_fallback and index == 0) return .off;
    const name = catalog.candidates(models, providers, query).nth(index - @intFromBool(has_fallback)) orelse return null;
    return .{ .model = name };
}
pub fn indexOf(fallback: Fallback, models: []const cfg.Model, providers: ?[]const Provider, query: []const u8, current: ?[]const u8) usize {
    const name = current orelse return 0;
    var n: usize = @intFromBool(catalog.matches(fallback.label(), query));
    var it = catalog.candidates(models, providers, query);
    while (it.next()) |candidate| : (n += 1) {
        if (std.mem.eql(u8, candidate, name)) return n;
    }
    return 0; // Never synthesize a missing current model.
}
/// Fixed-size identity proof over the complete catalog. Null providers means empty.
pub fn fingerprint(models: []const cfg.Model, providers: ?[]const Provider) ?Fingerprint {
    const entries = providers orelse &.{};
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(std.mem.asBytes(&models.len));
    for (models) |model| {
        if (model.name.len > max_name_bytes) return null;
        catalog.hashString(&hash, model.name);
        catalog.hashString(&hash, @tagName(model.protocol));
    }
    hash.update(std.mem.asBytes(&entries.len));
    for (entries) |entry| {
        if (entry.name.len > max_name_bytes) return null;
        catalog.hashString(&hash, entry.name);
    }
    return hash.finalResult();
}
pub fn rows(a: std.mem.Allocator, menu: Menu, fallback: Fallback, models: []const cfg.Model, providers: ?[]const Provider, query: []const u8, columns: usize, max_rows: usize) !Rows {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    if (max_rows == 0) return .{ .lines = try out.toOwnedSlice(a) };
    const has_fallback = catalog.matches(fallback.label(), query);
    var it = catalog.candidates(models, providers, query);
    const total = it.count() + @intFromBool(has_fallback);
    if (total == 0) {
        try text.appendClippedRow(a, &out, "No matching models", columns);
        return .{ .lines = try out.toOwnedSlice(a) };
    }
    const selected = @min(menu.selected, total - 1);
    // Shared popup paints a u16 check mask; keep the provider-style window
    // bounded even when the catalog or terminal is very large.
    const visible = @min(@min(max_rows, 10), total);
    const start = @min(selected -| (visible / 2), total - visible);
    var complete = false;
    it.skip(start -| @intFromBool(has_fallback));
    for (start..start + visible) |index| {
        const label = if (has_fallback and index == 0) fallback.label() else it.next().?;
        const raw = try std.fmt.allocPrint(a, "{s}{s}", .{ if (index == selected) "> " else "  ", label });
        defer a.free(raw);
        if (index == selected) complete = text.width(raw) <= columns;
        try text.appendClippedRow(a, &out, raw, columns);
    }
    if (max_rows > out.items.len) try text.appendClippedRow(a, &out, "Up/Down select  Enter save  Left/Esc back; chat model unchanged", columns);
    const proof = if (!menu.pasted and menu.selected < total and complete) fingerprint(models, providers) else null;
    return .{ .lines = try out.toOwnedSlice(a), .selected_line = selected - start, .can_confirm = proof != null, .picker_fingerprint = proof };
}
