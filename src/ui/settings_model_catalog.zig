//! Borrowed, catalog-order model names for settings pickers. Preserve exact
//! IDs (including duplicates); protocol, capacity and custom entry are irrelevant.
const std = @import("std");
const cfg = @import("../core/config.zig");
const Provider = @import("model_picker.zig").Provider;
pub const max_name_bytes = 1089;

fn eligible(name: []const u8, providers: []const Provider) bool {
    if (name.len == 0 or name.len > max_name_bytes or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return false;
    if (slash == 0 or slash + 1 == name.len) return false;
    for (providers) |entry| if (std.mem.eql(u8, entry.name, name[0..slash])) return true;
    return false;
}

pub fn matches(label: []const u8, query: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n\x0b\x0c");
    while (tokens.next()) |token| if (std.ascii.findIgnoreCase(label, token) == null) return false;
    return true;
}

pub fn candidates(models: []const cfg.Model, providers: ?[]const Provider, query: []const u8) Candidates {
    return .{ .remaining = models, .providers = providers orelse &.{}, .query = query };
}

pub const Candidates = struct {
    remaining: []const cfg.Model,
    providers: []const Provider,
    query: []const u8,

    pub fn next(self: *Candidates) ?[]const u8 {
        while (self.remaining.len != 0) {
            const name = self.remaining[0].name;
            self.remaining = self.remaining[1..];
            if (eligible(name, self.providers) and matches(name, self.query)) return name;
        }
        return null;
    }

    pub fn count(self: Candidates) usize {
        var it = self;
        var n: usize = 0;
        while (it.next() != null) n += 1;
        return n;
    }

    pub fn skip(self: *Candidates, n: usize) void {
        for (0..n) |_| _ = self.next() orelse return;
    }

    pub fn nth(self: Candidates, index: usize) ?[]const u8 {
        var it = self;
        it.skip(index);
        return it.next();
    }
};

/// Both identity proofs frame strings the same way, but cover different fields.
pub fn hashString(hash: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    hash.update(std.mem.asBytes(&value.len));
    hash.update(value);
}
