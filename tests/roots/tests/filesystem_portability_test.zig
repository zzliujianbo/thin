//! Focused platform invariants without importing App, TTY or worker IPC.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const context = @import("../core/session_context.zig");
const t = std.testing;

const TempProject = @import("temp_project.zig");

fn openFile(parent: c_int, name: [*:0]const u8) !c_int {
    const fd = fs.openAt(parent, name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
    if (fd < 0) return fs.osError();
    return fd;
}
