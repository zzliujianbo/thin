//! Per-user terminal settings. Kept out of credentials and conversation state.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const Store = @import("../app/auth_store.zig").Store;
pub const Preferences = struct {
    light: bool = false,
    animations: bool = true,
    bell: bool = true,
    reasoning: bool = true,
    detailed: bool = true,
    chinese: bool = false,

    pub fn toggle(self: *Preferences, index: usize) void {
        inline for (fields, 0..) |field, i| if (index == i) {
            @field(self, field) = !@field(self, field);
        };
    }
};
const fields = @typeInfo(Preferences).@"struct".field_names;
pub const count = fields.len;
const filename = "display.json";

fn read(store: *Store) !Preferences {
    const a = store.root.allocator;
    const bytes = store.root.readBinary(a, filename, 4096) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Preferences, a, bytes, .{});
    defer parsed.deinit();
    return parsed.value;
}

pub fn load(a: std.mem.Allocator, io: std.Io, home: []const u8) !Preferences {
    var store = try Store.openExisting(a, io, home);
    defer store.deinit();
    return read(&store);
}

/// Merge just the edited field while holding the directory lock. Environment
/// overrides and another terminal's preferences must not leak into this write.
pub fn save(a: std.mem.Allocator, io: std.Io, home: []const u8, index: usize, next: Preferences) !void {
    var store = try Store.open(a, io, home);
    defer store.deinit();
    if (!try fs.tryPublicationLock(io, store.root.dir.handle)) return error.SettingsBusy;
    var disk = try read(&store);
    inline for (fields, 0..) |field, i| if (index == i) {
        @field(disk, field) = @field(next, field);
    };
    const bytes = try std.json.Stringify.valueAlloc(a, disk, .{});
    defer a.free(bytes);
    try fs.publishPrivate(io, store.root.dir.handle, filename, bytes, .replace);
}
