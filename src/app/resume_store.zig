//! Bounded checkpoints with atomic publication and cooperative writer leases.
//! Reads ignore old markers/digests. Each complete read captures the next write's
//! CAS baseline. Read-only leases do not acquire writer locks, so an active
//! session remains viewable. Digests detect writes; they do not authenticate.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const logs = @import("log_store.zig");
const ids = @import("session_id.zig");
const Hash = std.crypto.hash.sha2.Sha256;

fn name(buffer: []u8, id: ids.Id, suffix: []const u8) ![:0]u8 {
    if (!ids.valid(id)) return error.InvalidSessionID;
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ id, suffix }, 0);
}

const Snapshot = struct { file: std.Io.File, size: usize, mtime: std.Io.Timestamp, ctime: std.Io.Timestamp };

fn openSnapshot(root: *fs.Root, dir: c_int, id: ids.Id) !?Snapshot {
    var buffer: [64]u8 = undefined;
    const path = try name(&buffer, id, ".session");
    const fd = fs.openAt(dir, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (fd < 0) return if (fs.errno() == .NOENT) null else fs.osError();
    errdefer fs.closeFd(fd);
    const file = fs.fileFromFd(fd);
    const stat = try file.stat(root.io);
    if (stat.kind != .file) return error.UnsafeResumeFile;
    if (stat.size == 0) return error.InvalidResumeLength;
    return .{ .file = file, .size = std.math.cast(usize, stat.size) orelse return error.InvalidResumeLength, .mtime = stat.mtime, .ctime = stat.ctime };
}

fn checkEnd(root: *fs.Root, snap: Snapshot) !void {
    // EOF alone cannot detect a same-length edit to an already-read chunk.
    const after = try snap.file.stat(root.io);
    if (after.size != snap.size or !std.meta.eql(after.mtime, snap.mtime) or !std.meta.eql(after.ctime, snap.ctime)) return error.FileChanged;
}

fn readFile(root: *fs.Root, dir: c_int, id: ids.Id) !?[]u8 {
    const snap = try openSnapshot(root, dir, id) orelse return null;
    defer fs.closeFd(snap.file.handle);
    const bytes = try root.allocator.alloc(u8, snap.size);
    errdefer root.allocator.free(bytes);
    if (try snap.file.readPositionalAll(root.io, bytes, 0) != bytes.len) return error.FileChanged;
    try checkEnd(root, snap);
    return bytes;
}

fn checkPrevious(root: *fs.Root, dir: c_int, id: ids.Id, expected: ?[32]u8) !void {
    const snap = try openSnapshot(root, dir, id) orelse return if (expected != null) error.ResumeConflict else {};
    defer fs.closeFd(snap.file.handle);
    const wanted = expected orelse return error.ResumeConflict;
    var hash = Hash.init(.{});
    var buf: [32 * 1024]u8 = undefined;
    var offset: usize = 0;
    while (offset < snap.size) {
        const chunk = buf[0..@min(buf.len, snap.size - offset)];
        if (try snap.file.readPositionalAll(root.io, chunk, offset) != chunk.len) return error.FileChanged;
        hash.update(chunk);
        offset += chunk.len;
    }
    try checkEnd(root, snap);
    if (!std.mem.eql(u8, &hash.finalResult(), &wanted)) return error.ResumeConflict;
}

const session_metadata = @import("../core/session_metadata.zig");
const codec = @import("resume_codec.zig");
const cfg = @import("../core/config.zig");
pub const Summary = session_metadata.SavedSession;

/// Only the interactive picker reads these prefixes, newest first. Keep the
/// normal metadata scans, activity probes and latest-session lookup cheap.
pub fn fillPickerTitles(a: std.mem.Allocator, io: std.Io, current_project: []const u8, rows: []Summary, environ: *const std.process.Environ.Map) !void {
    for (rows) |row| {
        if (row.title.len == 0) break;
    } else return;
    // Check the existing configuration once per picker, without initializing
    // or changing it. If unavailable, keep the short ID as a safe fallback.
    const home = environ.get("HOME") orelse return;
    var store = @import("auth_store.zig").Store.openExisting(a, io, home) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return,
    };
    defer store.deinit();
    var parsed = store.loadExisting() catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return,
    };
    defer cfg.release(&parsed);
    const filter = codec.TitleFilter{ .environ = environ, .config = &parsed.value };
    var budget: usize = 8 * 1024 * 1024;
    for (rows) |*row| {
        if (budget == 0) break;
        if (row.title.len != 0) continue;
        row.title = previewTitle(a, io, row.project orelse current_project, row.id, &budget, filter) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => continue,
        };
    }
}

fn previewTitle(a: std.mem.Allocator, io: std.Io, project: []const u8, id: ids.Id, budget: *usize, filter: codec.TitleFilter) !session_metadata.Title {
    var root = try fs.Root.open(a, io, project);
    defer root.deinit();
    const dir = try logs.openExistingDirectory(&root);
    defer fs.closeFd(dir);
    const snap = try openSnapshot(&root, dir, id) orelse return .{};
    defer fs.closeFd(snap.file.handle);
    const count = @min(snap.size, budget.*, 256 * 1024);
    budget.* -= count;
    const bytes = try a.alloc(u8, count);
    defer {
        std.crypto.secureZero(u8, bytes);
        a.free(bytes);
    }
    if (try snap.file.readPositionalAll(io, bytes, 0) != count) return .{};
    try checkEnd(&root, snap);
    return codec.previewTitle(a, bytes, snap.size, filter);
}

fn readTitle(root: *fs.Root, dir: c_int, id: ids.Id) session_metadata.Title {
    var filename: [64]u8 = undefined;
    const path = name(&filename, id, ".title") catch return .{};
    const fd = fs.openAt(dir, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (fd < 0) return .{};
    defer fs.closeFd(fd);
    const file = fs.fileFromFd(fd);
    const stat = file.stat(root.io) catch return .{};
    if (stat.kind != .file or stat.size == 0 or stat.size > 256) return .{};
    var bytes: [257]u8 = undefined;
    const n = file.readPositionalAll(root.io, &bytes, 0) catch return .{};
    if (n != stat.size) return .{};
    return session_metadata.Title.fromText(bytes[0..n]);
}

fn checkpointId(filename: []const u8) ?ids.Id {
    if (filename.len != 32 + ".session".len or !std.mem.endsWith(u8, filename, ".session")) return null;
    const id: ids.Id = filename[0..32].*;
    return if (ids.valid(id)) id else null;
}

fn regularStat(root: *fs.Root, dir: std.Io.Dir, path: []const u8) !?std.Io.File.Stat {
    const stat = dir.statFile(root.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return if (stat.kind == .file) stat else null;
}

/// Select the latest nonempty checkpoint from metadata alone; titles and
/// checkpoint contents are not opened. Keep the filesystem's full precision.
pub fn latest(root: *fs.Root) !?ids.Id {
    const fd = logs.openExistingDirectory(root) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer fs.closeFd(fd);
    const dir: std.Io.Dir = .{ .handle = fd };
    var iterator = dir.iterate();
    var best: ?struct { id: ids.Id, ns: i96 } = null;
    while (try iterator.next(root.io)) |entry| {
        const id = checkpointId(entry.name) orelse continue;
        const stat = try regularStat(root, dir, entry.name) orelse continue;
        if (stat.size == 0) continue;
        const ns = stat.mtime.toNanoseconds();
        if (best) |b| {
            if (ns < b.ns or (ns == b.ns and std.mem.order(u8, &id, &b.id) != .lt)) continue;
        }
        best = .{ .id = id, .ns = ns };
    }
    return if (best) |b| b.id else null;
}

/// Look up one cataloged checkpoint without enumerating the project or reading
/// checkpoint contents. Only a nonempty regular file represents saved work.
pub fn summary(root: *fs.Root, id: ids.Id) !?Summary {
    const fd = logs.openExistingDirectory(root) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer fs.closeFd(fd);
    var filename: [64]u8 = undefined;
    const path = try name(&filename, id, ".session");
    const stat = try regularStat(root, .{ .handle = fd }, path) orelse return null;
    if (stat.size == 0) return null;
    return .{ .id = id, .modified_ms = @intCast(stat.mtime.toMilliseconds()), .title = readTitle(root, fd, id) };
}

/// List checkpoint metadata in this project only. No checkpoint content is read,
/// and a missing namespace stays missing. Candidate metadata is inspected
/// relative to the validated directory without following final symlinks.
pub fn list(root: *fs.Root, allocator: std.mem.Allocator) ![]Summary {
    const fd = logs.openExistingDirectory(root) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc(Summary, 0),
        else => return err,
    };
    defer fs.closeFd(fd);
    const dir: std.Io.Dir = .{ .handle = fd };
    var iterator = dir.iterate();
    var items: std.ArrayList(Summary) = .empty;
    errdefer items.deinit(allocator);
    while (try iterator.next(root.io)) |entry| {
        const id = checkpointId(entry.name) orelse continue;
        const stat = try regularStat(root, dir, entry.name) orelse continue;
        try items.append(allocator, .{ .id = id, .modified_ms = @intCast(stat.mtime.toMilliseconds()), .title = readTitle(root, fd, id) });
    }
    std.mem.sort(Summary, items.items, {}, struct {
        fn less(_: void, a: Summary, b: Summary) bool {
            if (a.modified_ms != b.modified_ms) return a.modified_ms > b.modified_ms;
            return std.mem.order(u8, &a.id, &b.id) == .lt;
        }
    }.less);
    return items.toOwnedSlice(allocator);
}

/// Mark an existing checkpoint as used now without touching its bytes. The
/// listing reads this mtime as the session's last-use time; a missing
/// checkpoint is not an error (a new session gets its first save timestamp).
pub fn touch(root: *fs.Root, id: ids.Id) !void {
    const fd = logs.openExistingDirectory(root) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer fs.closeFd(fd);
    var buffer: [64]u8 = undefined;
    const path = try name(&buffer, id, ".session");
    const file_fd = fs.openAt(fd, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (file_fd < 0) return if (fs.errno() == .NOENT) {} else fs.osError();
    defer fs.closeFd(file_fd);
    const file = fs.fileFromFd(file_fd);
    const stat = try file.stat(root.io);
    if (stat.kind != .file) return error.UnsafeResumeFile;
    if (std.c.futimens(file_fd, null) != 0) return fs.osError();
}

pub const Lease = struct {
    directory_fd: c_int,
    lock_fd: c_int,
    id: ids.Id,
    expected: ?[32]u8,
    writable: bool,

    pub fn deinit(self: *Lease) void {
        if (self.lock_fd >= 0) fs.closeFd(self.lock_fd);
        fs.closeFd(self.directory_fd);
        self.* = undefined;
    }

    /// Writable opens take an exclusive writer lock. On SessionInUse, use
    /// open(..., false) to view history without a lock or permission to save.
    pub fn open(root: *fs.Root, id: ids.Id, writable: bool) !Lease {
        if (!ids.valid(id)) return error.InvalidSessionID;
        const dir = logs.openExistingDirectory(root) catch |err| return if (err == error.FileNotFound) error.ResumeNotFound else err;
        errdefer fs.closeFd(dir);
        if (!writable) return .{ .directory_fd = dir, .lock_fd = -1, .id = id, .expected = null, .writable = false };
        var buffer: [64]u8 = undefined;
        const path = try name(&buffer, id, ".resume-lock");
        const fd = fs.openAt(dir, path, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0o600);
        if (fd < 0) return if (fs.errno() == .ROFS) error.ReadOnlyFileSystem else fs.osError();
        errdefer fs.closeFd(fd);
        const stat = try fs.fileFromFd(fd).stat(root.io);
        if (stat.kind != .file) return error.UnsafeResumeFile;
        if (fs.flock(fd, fs.LOCK.EX | fs.LOCK.NB) != 0) return if (fs.errno() == .AGAIN) error.SessionInUse else fs.osError();
        return .{ .directory_fd = dir, .lock_fd = fd, .id = id, .expected = null, .writable = true };
    }

    /// Fresh IDs only. The lock is never unlinked or replaced; its inode remains
    /// the cooperative ownership anchor across atomic checkpoint replacements.
    pub fn create(root: *fs.Root, id: ids.Id) !Lease {
        if (!ids.valid(id)) return error.InvalidSessionID;
        const dir = try logs.openCheckpointDirectory(root);
        errdefer fs.closeFd(dir);
        var buffer: [64]u8 = undefined;
        const path = try name(&buffer, id, ".resume-lock");
        const fd = fs.openAt(dir, path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0o600);
        if (fd < 0) return fs.osError();
        errdefer fs.closeFd(fd);
        if (std.c.fchmod(fd, 0o600) != 0) return fs.osError();
        if (fs.flock(fd, fs.LOCK.EX | fs.LOCK.NB) != 0) return error.SessionInUse;
        return .{ .directory_fd = dir, .lock_fd = fd, .id = id, .expected = null, .writable = true };
    }

    pub fn load(self: *Lease, root: *fs.Root) ![]u8 {
        const bytes = (try readFile(root, self.directory_fd, self.id)) orelse return error.ResumeNotFound;
        var digest: [32]u8 = undefined;
        Hash.hash(bytes, &digest, .{});
        self.expected = digest;
        return bytes;
    }

    pub fn getTitle(self: *const Lease, root: *fs.Root) session_metadata.Title {
        return readTitle(root, self.directory_fd, self.id);
    }

    /// Only a successfully saved or loaded checkpoint may acquire a sidecar.
    pub fn saveTitle(self: *Lease, root: *fs.Root, title: session_metadata.Title) !void {
        return self.publishTitle(root, title, true);
    }

    pub fn createTitle(self: *Lease, root: *fs.Root, title: session_metadata.Title) !session_metadata.Title {
        self.publishTitle(root, title, false) catch |err| {
            // A valid name published after the initial read wins the race.
            // An unreadable or invalid file must still surface as a failure.
            if (err == error.PathAlreadyExists) {
                const existing = self.getTitle(root);
                if (existing.len != 0) return existing;
            }
            return err;
        };
        return title;
    }

    fn publishTitle(self: *Lease, root: *fs.Root, title: session_metadata.Title, replace: bool) !void {
        if (!self.writable) return error.ResumeReadOnly;
        if (self.expected == null) return error.ResumeNotFound;
        var buffer: [64]u8 = undefined;
        const path = try name(&buffer, self.id, ".title");
        try fs.publishPrivate(root.io, self.directory_fd, path, title.text(), if (replace) .replace else .create);
    }

    pub fn save(self: *Lease, root: *fs.Root, bytes: []const u8) !void {
        if (!self.writable) return error.ResumeReadOnly;
        if (bytes.len == 0) return error.InvalidResumeLength;
        try checkPrevious(root, self.directory_fd, self.id, self.expected);
        var buffer: [64]u8 = undefined;
        const path = try name(&buffer, self.id, ".session");
        try fs.publishPrivate(root.io, self.directory_fd, path, bytes, if (self.expected != null) .replace else .create);
        var digest: [32]u8 = undefined;
        Hash.hash(bytes, &digest, .{});
        self.expected = digest;
    }
};

/// Join outcome, not the poll clock. `done == false` is the only timeout:
/// a failure observed after the worker returns is that failure.
pub fn classifySave(done: bool, failure: ?anyerror) !void {
    if (!done) return error.ResumeSaveTimeout;
    if (failure) |err| return err;
}

/// Exit save on a worker so the caller can keep polling signals. The poll
/// window is not the outcome: cancel/join runs first, and only a worker that
/// is still unfinished after that join is `ResumeSaveTimeout`. A slow disk
/// that finishes during the join is success. Bytes and Root stay alive until
/// the join. A failed save never causes model or tool retries.
pub fn saveFinal(root: *fs.Root, id: ids.Id, existing: ?*Lease, bytes: []const u8) !void {
    const Work = struct {
        root: *fs.Root,
        id: ids.Id,
        existing: ?*Lease,
        bytes: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.save() catch |err| {
                self.failure = err;
            };
        }
        fn save(self: *@This()) !void {
            if (self.existing) |lease| return lease.save(self.root, self.bytes);
            var lease = try Lease.create(self.root, self.id);
            defer lease.deinit();
            try lease.save(self.root, self.bytes);
        }
    };
    var work = Work{ .root = root, .id = id, .existing = existing, .bytes = bytes };
    var future = try std.Io.concurrent(root.io, Work.run, .{&work});
    const start = std.Io.Clock.awake.now(root.io);
    while (!work.done.load(.acquire)) {
        if (start.durationTo(std.Io.Clock.awake.now(root.io)).toMilliseconds() >= 1000) break;
        try std.Io.sleep(root.io, .fromMilliseconds(2), .awake);
    }
    // Join before classifying. await does not request cancellation, so a slow
    // write that outlasts the poll can still publish successfully.
    // ResumeSaveTimeout is only when the worker is still unfinished after that join.
    future.await(root.io);
    return classifySave(work.done.load(.acquire), work.failure);
}
