//! Bounded multi-select proxy model candidates. Presentation only: the owner
//! saves every toggle, publishes the resulting list, and no network is touched.
//! Candidates are the full catalog intersected with logged-in provider aliases;
//! full provider/raw-ID text, case and inner slashes are preserved and neither
//! protocol nor context capacity filters a model out.
const std = @import("std");
const cfg = @import("../core/config.zig");
const text = @import("text.zig");
const catalog = @import("settings_model_catalog.zig");
pub const Menu = @import("provider_picker.zig").Picker;
pub const Rows = @import("settings_menu.zig").Rows;
pub const Provider = @import("model_picker.zig").Provider;
pub const max_name_bytes = catalog.max_name_bytes;
pub const Fingerprint = [32]u8;

/// No Off row: proxy routing is a per-model list, never a global switch.
pub fn count(models: []const cfg.Model, providers: ?[]const Provider, query: []const u8) usize {
    return catalog.candidates(models, providers, query).count();
}

pub fn candidate(models: []const cfg.Model, providers: ?[]const Provider, query: []const u8, index: usize) ?[]const u8 {
    return catalog.candidates(models, providers, query).nth(index);
}

/// Exact, case-sensitive membership of the owner-published list.
pub fn isSelected(selected_models: []const []const u8, name: []const u8) bool {
    for (selected_models) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

/// Fixed-size identity proof over the candidates, the selected list and the
/// configured host/port state, without allocating a snapshot.
pub fn fingerprint(models: []const cfg.Model, providers: ?[]const Provider, selected_models: []const []const u8, proxy_configured: bool, proxy_address: ?[]const u8, proxy_port: u16) ?Fingerprint {
    const address = proxy_address orelse "";
    if (address.len > cfg.max_proxy_endpoint_bytes) return null;
    var it = catalog.candidates(models, providers, "");
    const candidates = it.count();
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(std.mem.asBytes(&candidates));
    while (it.next()) |name| catalog.hashString(&hash, name);
    const flags = [1]u8{@intFromBool(proxy_configured)};
    hash.update(&flags);
    // The endpoint is part of the identity: a concurrent address change must
    // invalidate the acknowledged model toggle.
    catalog.hashString(&hash, address);
    hash.update(std.mem.asBytes(&proxy_port));
    hash.update(std.mem.asBytes(&selected_models.len));
    for (selected_models) |name| {
        if (name.len > max_name_bytes) return null;
        catalog.hashString(&hash, name);
    }
    return hash.finalResult();
}

pub fn rows(a: std.mem.Allocator, menu: Menu, models: []const cfg.Model, providers: ?[]const Provider, selected_models: []const []const u8, proxy_configured: bool, proxy_address: ?[]const u8, proxy_port: u16, query: []const u8, columns: usize, max_rows: usize) !Rows {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |line| a.free(line);
        out.deinit(a);
    }
    if (max_rows == 0) return .{ .lines = try out.toOwnedSlice(a) };
    var it = catalog.candidates(models, providers, query);
    const total = it.count();
    var selected_line: ?usize = null;
    var complete = false;
    const candidate_rows = max_rows - @intFromBool(!proxy_configured);
    if (total == 0) {
        if (candidate_rows != 0) try text.appendClippedRow(a, &out, "No matching models", columns);
    } else if (candidate_rows != 0) {
        const selected = @min(menu.selected, total - 1);
        // Shared popup paints a bounded window; keep provider-picker geometry.
        const visible = @min(@min(candidate_rows, 10), total);
        const start = @min(selected -| (visible / 2), total - visible);
        it.skip(start);
        for (start..start + visible) |index| {
            const name = it.next().?;
            const raw = try std.fmt.allocPrint(a, "{s}[{c}] {s}", .{
                if (index == selected) "> " else "  ",
                if (isSelected(selected_models, name)) @as(u8, 'x') else @as(u8, ' '),
                name,
            });
            defer a.free(raw);
            if (index == selected) complete = text.width(raw) <= columns;
            try text.appendClippedRow(a, &out, raw, columns);
        }
        selected_line = selected - start;
    }
    if (!proxy_configured) {
        try text.appendClippedRow(a, &out, "Set Proxy → Address first. Esc goes back.", columns);
    } else if (max_rows > out.items.len) try text.appendClippedRow(a, &out, "Up/Down select  Enter toggle  Left/Esc back", columns);
    const proof = if (proxy_configured and !menu.pasted and menu.selected < total and complete)
        fingerprint(models, providers, selected_models, proxy_configured, proxy_address, proxy_port)
    else
        null;
    return .{ .lines = try out.toOwnedSlice(a), .selected_line = selected_line, .can_confirm = proof != null, .picker_fingerprint = proof };
}
