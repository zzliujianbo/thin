//! A private HOME for tests. No user configuration or process environment is inherited.
const std = @import("std");
const TempHome = @This();

tmp: std.testing.TmpDir,
env: std.process.Environ.Map,
buffer: [4096]u8 = undefined,
len: usize = 0,

pub fn init() !TempHome {
    var home = try initEmpty();
    errdefer home.deinit();
    try home.env.put("HOME", home.path());
    return home;
}

/// Some stores receive an explicit path and must start with an empty environment.
pub fn initEmpty() !TempHome {
    var home: TempHome = .{
        .tmp = std.testing.tmpDir(.{}),
        .env = std.process.Environ.Map.init(std.testing.allocator),
    };
    errdefer home.deinit();
    home.len = try home.tmp.dir.realPath(std.testing.io, &home.buffer);
    return home;
}

pub fn path(self: *const TempHome) []const u8 {
    return self.buffer[0..self.len];
}

pub fn deinit(self: *TempHome) void {
    self.env.deinit();
    self.tmp.cleanup();
}
