//! Own the temporary directory for exactly as long as its filesystem root.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const TempProject = @This();

tmp: std.testing.TmpDir,
root: fs.Root,

pub fn openRoot(dir: std.Io.Dir) !fs.Root {
    var path: [4096]u8 = undefined;
    const n = try dir.realPath(std.testing.io, &path);
    return fs.Root.open(std.testing.allocator, std.testing.io, path[0..n]);
}

pub fn init() !TempProject {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    return .{ .tmp = tmp, .root = try openRoot(tmp.dir) };
}

pub fn deinit(self: *TempProject) void {
    self.root.deinit();
    self.tmp.cleanup();
}
