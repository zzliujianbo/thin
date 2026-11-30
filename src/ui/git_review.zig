//! Read-only history of the nearest Git worktree discovered from `project`.
const std = @import("std");
const display = @import("../util/display_text.zig");

pub const Commit = struct {
    id: []const u8,
    /// Physical first parent, even at a shallow boundary. Its object may be absent.
    parent: ?[]const u8,
    date: []const u8, // UTC committer date, YYYY-MM-DD
    subject: []const u8,
};

const limit = 30;
const stdout_limit = 512 * 1024;
const subject_limit = 160;
const argv = [_][]const u8{
    "/usr/bin/git",
    "--no-pager",
    "--no-replace-objects",
    "-c",
    "core.fsmonitor=false",
    "log",
    std.fmt.comptimePrint("--max-count={d}", .{limit}),
    "--pretty=raw",
    "--encoding=UTF-8",
    "--no-abbrev-commit",
    "--no-show-signature",
    "--no-notes",
    "--no-decorate",
    "--no-color",
    "--no-patch",
    "-z",
    "--",
};

/// The caller's arena owns the result and strings. No partial list on failure.
/// Raw pretty format is deliberate: %P erases the parent of a shallow tip.
/// A single local Git invocation also avoids racing HEAD between queries.
pub fn load(allocator: std.mem.Allocator, io: std.Io, project: []const u8) ![]const Commit {
    if (project.len == 0 or std.mem.indexOfScalar(u8, project, 0) != null) return error.InvalidProject;
    const dir = try std.Io.Dir.cwd().openDir(io, project, .{});
    defer dir.close(io);

    // Raw messages/signatures and process buffers never live in the UI arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("LC_ALL", "C");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_ALLOW_PROTOCOL", ""); // including older Git without NO_LAZY_FETCH

    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(1500) });
    const child = try std.process.spawn(io, .{ .argv = &argv, .cwd = .{ .dir = dir }, .environ_map = &env, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    return parse(allocator, try collect(a, io, child, deadline));
}

// On Linux and macOS std.process.run's timeout covers pipe fills, not wait after
// EOF, and Child.kill sends TERM then waits without escalation. Use one deadline
// for both phases and KILL the exact, still-owned child on failure.
fn collect(a: std.mem.Allocator, io: std.Io, child: std.process.Child, deadline: std.Io.Clock.Timestamp) ![]const u8 {
    const c = std.c;
    const pid = child.id.?;
    var owned = true;
    defer child.stdout.?.close(io);
    defer child.stderr.?.close(io);
    defer if (owned) {
        _ = c.kill(pid, .KILL);
        while (c.waitpid(pid, null, 0) < 0 and std.posix.errno(-1) == .INTR) {}
    };
    var storage: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (true) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        reader.fill(512, .{ .deadline = deadline }) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try reader.checkAnyError();
        if (reader.reader(0).bufferedLen() > stdout_limit or reader.reader(1).bufferedLen() > 8192) return error.StreamTooLong;
    }
    try reader.checkAnyError();
    while (true) {
        var status: c_int = undefined;
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) {
            owned = false;
            if (status == 0) return reader.toOwnedSlice(0);
            const message = reader.reader(1).buffered();
            if (std.mem.startsWith(u8, message, "fatal: not a git repository")) return error.NotGitRepository;
            if (std.mem.endsWith(u8, message, "does not have any commits yet\n")) return error.EmptyGitHistory;
            return error.GitHistoryUnavailable;
        }
        if (rc < 0) switch (std.posix.errno(rc)) {
            .INTR => {},
            .CHILD => {
                owned = false;
                return error.ChildOwnershipLost;
            },
            else => return error.WaitFailed,
        };
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn isOid(value: []const u8, len: usize) bool {
    if ((len != 40 and len != 64) or value.len != len) return false;
    for (value) |c| switch (c) {
        'a'...'f', '0'...'9' => {},
        else => return false,
    };
    return true;
}

fn field(line: []const u8, prefix: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return error.InvalidGitHistory;
    return line[prefix.len..];
}

fn committerDate(a: std.mem.Allocator, line: []const u8) ![]const u8 {
    const value = try field(line, "committer ");
    var parts = std.mem.splitBackwardsScalar(u8, value, ' ');
    const tz = parts.next() orelse return error.InvalidGitHistory;
    const seconds = parts.next() orelse return error.InvalidGitHistory;
    if (tz.len != 5 or (tz[0] != '+' and tz[0] != '-') or seconds.len == 0) return error.InvalidGitHistory;
    for (tz[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidGitHistory;
    for (seconds) |c| if (!std.ascii.isDigit(c)) return error.InvalidGitHistory;
    const ts: std.time.epoch.EpochSeconds = .{ .secs = std.fmt.parseUnsigned(u64, seconds, 10) catch return error.InvalidGitHistory };
    if (ts.secs > 253402300799) return error.InvalidGitHistory; // 9999-12-31 23:59:59 UTC
    const yd = ts.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 });
}

fn parse(a: std.mem.Allocator, bytes: []const u8) ![]const Commit {
    if (bytes.len == 0) return error.EmptyGitHistory;
    var rows: [limit]Commit = undefined;
    var count: usize = 0;
    var records = std.mem.splitScalar(u8, bytes, 0);
    while (records.next()) |record| {
        if (count == limit) return error.InvalidGitHistory;
        // Never search the body for headers: a subject is untrusted arbitrary text.
        if (!std.mem.endsWith(u8, record, "\n")) return error.InvalidGitHistory;
        // Git omits the blank separator for commits with no message.
        const split = std.mem.indexOf(u8, record, "\n\n") orelse record.len;
        var lines = std.mem.splitScalar(u8, record[0..split], '\n');
        const id = try field(lines.next().?, "commit ");
        const len = if (count == 0) id.len else rows[0].id.len;
        if (!isOid(id, len) or !isOid(try field(lines.next() orelse "", "tree "), len)) return error.InvalidGitHistory;
        var first: ?[]const u8 = null;
        var line = lines.next() orelse return error.InvalidGitHistory;
        while (std.mem.startsWith(u8, line, "parent ")) {
            const parent = line["parent ".len..];
            if (!isOid(parent, len)) return error.InvalidGitHistory;
            if (first == null) first = parent;
            line = lines.next() orelse return error.InvalidGitHistory;
        }
        _ = try field(line, "author ");
        const date = try committerDate(a, lines.next() orelse "");
        while (lines.next()) |extra| {
            if (std.mem.startsWith(u8, extra, "parent ")) return error.InvalidGitHistory;
        }
        var message = std.mem.splitScalar(u8, record[@min(split + 2, record.len)..], '\n');
        const title = while (message.next()) |body_line| {
            if (body_line.len == 0) continue;
            const text = std.mem.trim(u8, try field(body_line, "    "), " \t\r");
            if (text.len > 0) break text;
        } else "";
        const safe = try display.sanitizePrefix(a, title, subject_limit);
        std.mem.replaceScalar(u8, safe.text, '\t', ' ');
        rows[count] = .{
            .id = try a.dupe(u8, id),
            .parent = if (first) |p| try a.dupe(u8, p) else null,
            .date = date,
            .subject = safe.text,
        };
        count += 1;
    }
    return a.dupe(Commit, rows[0..count]);
}
