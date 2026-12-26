//! UI display history only. Each append adds one stable command code, never arguments.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const meta = @import("../platform/metadata.zig");
const dirs = @import("log_store.zig");
const ids = @import("session_id.zig");
const Allocator = std.mem.Allocator;
const tail_limit = 256;

pub const Command = enum(u8) {
    review = 1,
    review_git = 2,
    usage = 3,
    jobs = 4,
    settings = 5,
    login = 6,
    model = 7,
    model_refresh = 8,
    new_session = 9,
    resume_list = 10,
    cd = 11,
    compact = 12,
    retry = 13,
    agents = 14,
    memory = 15,
    todo = 16,
    logout = 17,
    help = 18,
    rename = 19,

    pub fn label(self: Command) []const u8 {
        return switch (self) {
            .review => "/review",
            .review_git => "/review git",
            .usage => "/usage",
            .jobs => "/jobs",
            .agents => "/agents",
            .todo => "/todo",
            .memory => "/memory",
            .settings => "/settings",
            .login => "/login",
            .logout => "/logout",
            .help => "/help",
            .rename => "/rename",
            .model => "/model",
            .model_refresh => "/model --refresh",
            .new_session => "/new",
            .resume_list => "/resume",
            .cd => "/cd",
            .compact => "/compact",
            .retry => "/retry",
        };
    }
};

fn checkFile(st: meta.Metadata) !void {
    if (st.mode & std.c.S.IFMT != std.c.S.IFREG or st.mode & 0o7777 != 0o600 or
        st.uid != std.c.getuid() or st.nlink != 1) return error.UnsafeCommandFile;
}

fn open(root: *fs.Root, id: ids.Id, writing: bool) !c_int {
    if (!ids.valid(id)) return error.InvalidSessionID;
    var buf: [48]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&buf, "{s}.commands", .{id}, 0);
    const dir = dirs.openExistingDirectory(root) catch |err| if (writing and err == error.FileNotFound)
        try dirs.openCheckpointDirectory(root)
    else
        return err;
    defer fs.closeFd(dir);
    if ((try meta.statFd(dir)).uid != std.c.getuid()) return error.UnsafeLogDirectory;

    // Don't even open a known special file. Recheck the open inode under its
    // lock before writing: a pathname lookup alone cannot authorize a write.
    if (meta.statAt(dir, name, true)) |st| {
        try checkFile(st);
    } else |err| if (!writing or err != error.FileNotFound) return err;
    const fd = fs.openAt(dir, name, .{
        .ACCMODE = if (writing) .WRONLY else .RDONLY,
        .APPEND = writing,
        .CREAT = writing,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0o600);
    if (fd < 0) return fs.osError();
    errdefer fs.closeFd(fd);
    const lock: c_int = if (writing) fs.LOCK.EX else fs.LOCK.SH;
    if (fs.flock(fd, lock | fs.LOCK.NB) != 0) return if (fs.errno() == .AGAIN) error.CommandHistoryBusy else fs.osError();
    try checkFile(try meta.statFd(fd));
    if (!try fs.sameObjectAt(fd, dir, name)) return error.IdentityChanged;
    return fd;
}

/// Success means the byte was written, not fsync'd. Closing releases the lock.
pub fn append(root: *fs.Root, id: ids.Id, command: Command) !void {
    const fd = try open(root, id, true);
    defer fs.closeFd(fd);
    try fs.fileFromFd(fd).writeStreamingAll(root.io, &.{@backingInt(command)});
}

/// Caller owns the result. Unknown codes in the recent tail are skipped.
pub fn read(root: *fs.Root, id: ids.Id, a: Allocator) ![]Command {
    const fd = open(root, id, false) catch |err| if (err == error.FileNotFound) return &.{} else return err;
    defer fs.closeFd(fd);
    const size = (try meta.statFd(fd)).size;
    var bytes: [tail_limit]u8 = undefined;
    const tail = bytes[0..@min(size, tail_limit)];
    if (try fs.fileFromFd(fd).readPositionalAll(root.io, tail, size - tail.len) != tail.len) return error.FileChanged;
    var commands: [tail_limit]Command = undefined;
    var count: usize = 0;
    for (tail) |code| {
        commands[count] = std.enums.fromInt(Command, code) orelse continue;
        count += 1;
    }
    return a.dupe(Command, commands[0..count]);
}
