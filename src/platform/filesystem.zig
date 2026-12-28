//! POSIX dirfd-anchored files (Linux and macOS). Internal stores remain rooted.
//! File tools explicitly opt into absolute and parent paths for reads and writes.
//! Symlinks remain rejected. No terminal interaction.

const std = @import("std");
const line_stats = @import("../util/line_stats.zig");
const native = @import("filesystem_native.zig");

/// 文本读取结果：data 为独立复制的内容，offset 为字符对齐后的真实字节起点。
/// total_bytes 为文件总字节数，truncated 表示之后仍有未返回的内容。
pub const ReadResult = struct { data: []const u8, offset: u64, total_bytes: u64, truncated: bool };

/// Narrow target-aware libc boundary; callers keep their own failure policies.
pub const openAt = native.openAt;
pub const flock = native.flock;
pub const LOCK = native.LOCK;
pub const errno = native.errno;
pub const osError = native.osError;

/// Acquire a publication lock on the caller's open directory. False means only
/// contention/interruption exhausted the shared retry window; storage owners
/// keep their distinct busy errors. Does not close or unlock the descriptor.
pub fn tryPublicationLock(io: std.Io, fd: c_int) !bool {
    for (0..100) |_| {
        if (flock(fd, LOCK.EX | LOCK.NB) == 0) return true;
        const e = errno();
        if (e != .AGAIN and e != .INTR) return osError();
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return false;
}

fn fsyncFd(fd: c_int) !void {
    while (std.c.fsync(fd) != 0) {
        if (errno() != .INTR) return osError();
    }
}

/// Durable binary publication within an already-open directory. Only the owned
/// temporary inode is removed. Callers retain ownership of locks and CAS rules.
pub fn publishPrivate(io: std.Io, dir: c_int, leaf: [:0]const u8, bytes: []const u8, mode: enum { create, replace }) !void {
    if (leaf.len == 0 or std.mem.indexOfAny(u8, leaf, "/\x00") != null or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.InvalidPath;
    var buf: [80]u8 = undefined;
    var temp: [:0]u8 = undefined;
    const fd = for (0..16) |_| {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        temp = try std.fmt.bufPrintSentinel(&buf, ".tmp-{s}", .{std.fmt.bytesToHex(random, .lower)}, 0);
        if (std.mem.eql(u8, temp, leaf)) continue;
        const handle = openAt(dir, temp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0o600);
        if (handle >= 0) break handle;
        if (errno() != .EXIST) return osError();
    } else return error.TempNameExhausted;
    defer closeFd(fd);
    defer if (sameObjectAt(fd, dir, temp) catch false) {
        _ = std.c.unlinkat(dir, temp, 0);
    };
    try fileFromFd(fd).writePositionalAll(io, bytes, 0);
    if (std.c.fchmod(fd, 0o600) != 0) return osError();
    const st = try @import("metadata.zig").statFd(fd);
    if (st.mode & std.c.S.IFMT != std.c.S.IFREG or st.uid != std.c.getuid() or st.nlink != 1 or st.mode & 0o777 != 0o600) return error.InsecurePermissions;
    try fsyncFd(fd);
    if (!try sameObjectAt(fd, dir, temp)) return error.IdentityChanged;
    const rc = switch (mode) {
        .create => std.c.linkat(dir, temp, dir, leaf, 0),
        .replace => std.c.renameat(dir, temp, dir, leaf),
    };
    if (rc != 0) return osError();
    try fsyncFd(dir);
}

/// 关闭 fd，忽略返回值：关闭失败通常无法补救，且 fd 仍应视为已释放。
pub fn closeFd(fd: c_int) void {
    _ = std.c.close(fd);
}

/// 相对 parent 打开子目录，带 O_DIRECTORY | O_NOFOLLOW，返回的新 fd 由调用方关闭。
pub fn openDirectory(parent: c_int, name: [*:0]const u8) !c_int {
    const fd = openAt(parent, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (fd < 0) return if (errno() == .LOOP) error.NotDir else osError();
    return fd;
}

/// 把原始 fd 包装成 std.Io.File，不接管所有权，关闭仍需调用 closeFd。
pub fn fileFromFd(fd: c_int) std.Io.File {
    // 与 openat 的 O_NONBLOCK 保持一致，读取 FIFO 等特殊文件时不会阻塞。
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// Descriptor identity includes the device: inode numbers alone are not global.
pub fn sameObject(left: c_int, right: c_int) !bool {
    return (try native.identity(left)).eql(try native.identity(right));
}

/// Observations come from the same descriptor as the bytes. Partial reads
/// don't scan the rest of a possibly huge file. Complete reads also protect
/// against same-size edits within one filesystem clock tick.
pub const Revision = struct {
    identity: native.Identity,
    size: u64,
    modified: std.Io.Timestamp,
    changed: std.Io.Timestamp,
    digest: ?[32]u8 = null,

    pub fn capture(io: std.Io, fd: c_int) !Revision {
        const st = try fileFromFd(fd).stat(io);
        if (st.kind != .file) return error.NotRegularFile;
        return .{ .identity = try native.identity(fd), .size = st.size, .modified = st.mtime, .changed = st.ctime };
    }

    pub fn observe(self: *Revision, bytes: []const u8) void {
        if (bytes.len != self.size) return;
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(bytes, &digest, .{});
        self.digest = digest;
    }

    pub fn compare(self: Revision, now: Revision) !void {
        var expected = self;
        if (self.digest == null) expected.digest = now.digest;
        if (!std.meta.eql(now, expected)) return error.FileChanged;
    }

    pub fn check(self: Revision, io: std.Io, fd: c_int) !void {
        var metadata = self;
        metadata.digest = null;
        try metadata.compare(try capture(io, fd));
        const original = self.digest orelse return;
        var hasher = std.crypto.hash.Blake3.init(.{});
        var buf: [16384]u8 = undefined;
        var offset: u64 = 0;
        while (offset < self.size) {
            const block = buf[0..@min(buf.len, self.size - offset)];
            if (try fileFromFd(fd).readPositionalAll(io, block, offset) != block.len) return error.FileChanged;
            hasher.update(block);
            offset += block.len;
        }
        var actual: [32]u8 = undefined;
        hasher.final(&actual);
        if (!std.mem.eql(u8, &original, &actual)) return error.FileChanged;
        try metadata.compare(try capture(io, fd));
    }
};

pub const Replacement = struct {
    expected: ?Revision,
    published: ?Revision = null,
};

/// Compare an already-open object with the current protected directory entry.
/// fd stays open throughout: its inode cannot be reused during the comparison.
/// Query the protected leaf without opening it, even if unreadable/FIFO/device.
/// This is a fresh namespace snapshot, not a lock over later name changes.
pub fn sameObjectAt(fd: c_int, parent: c_int, name: [*:0]const u8) !bool {
    const leaf = std.mem.span(name);
    if (leaf.len == 0 or std.mem.indexOfScalar(u8, leaf, '/') != null or
        std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.InvalidPath;
    return (try native.identity(fd)).eql(try native.identityAt(parent, name));
}

/// 校验文本：必须是合法 UTF-8，且不含 \n \r \t 以外的控制字符和 DEL(127)；否则视为二进制或非法文本。
pub fn validateText(bytes: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    for (bytes) |c| if ((c < 32 and c != '\n' and c != '\r' and c != '\t') or c == 127)
        return error.BinaryFile;
}

/// 项目根目录。内部存储和文件工具的相对路径从该目录的 fd 开始解析。
pub const Root = struct {
    /// 根目录的 dirfd，由 open 创建，deinit 时关闭。
    dir: std.Io.Dir,
    /// 根目录的规范绝对路径（realPath 结果），仅用于词法包含检查。
    path: []const u8,
    /// 用于 stat/读写等 I/O 操作的 std.Io 实例。
    io: std.Io,
    /// 持有 path 等堆内存的分配器。
    allocator: std.mem.Allocator,

    /// 打开 path 作为根目录。拒绝空路径、NUL、".."；仅 Darwin 已验证的根用户系统别名
    /// /tmp、/var 可重写，其余路径中的符号链接仍因 O_NOFOLLOW 失败。
    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Root {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
        // Only Apple's verified root-owned system aliases are rewritten;
        // arbitrary HOME/project symlinks still fail the anchored nofollow walk.
        const canonical = if (@import("builtin").os.tag == .macos and std.fs.path.isAbsolute(path))
            try native.systemPath(allocator, path)
        else
            null;
        defer if (canonical) |owned| allocator.free(owned);
        const walk_path = canonical orelse path;
        // AT_FDCWD is target-dependent (-100 on Linux, -2 on Darwin).
        var fd = try openDirectory(std.c.AT.FDCWD, if (std.fs.path.isAbsolute(walk_path)) "/" else ".");
        errdefer closeFd(fd);
        var parts = std.mem.tokenizeScalar(u8, walk_path, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
            if (std.mem.eql(u8, part, ".")) continue;
            const z = try allocator.dupeSentinel(u8, part, 0);
            defer allocator.free(z);
            const next = try openDirectory(fd, z);
            closeFd(fd);
            fd = next;
        }
        // 用最终 fd 反查规范路径，供之后 relative() 做词法包含检查。
        const dir: std.Io.Dir = .{ .handle = fd };
        var buffer: [4096]u8 = undefined;
        const n = try dir.realPath(io, &buffer);
        return .{ .dir = dir, .path = try allocator.dupe(u8, buffer[0..n]), .io = io, .allocator = allocator };
    }

    /// Independent open description anchored to this inode, not the stored path.
    /// Caller owns the result. Never retain a pointer to a movable Root value.
    pub fn duplicate(self: *const Root) !Root {
        const fd = try openDirectory(self.dir.handle, ".");
        errdefer closeFd(fd);
        return .{ .dir = .{ .handle = fd }, .path = try self.allocator.dupe(u8, self.path), .io = self.io, .allocator = self.allocator };
    }

    /// 关闭根 fd，释放 path，并把 self 置为 undefined 以防误用。
    pub fn deinit(self: *Root) void {
        closeFd(self.dir.handle);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    /// Lexical containment check; actual operations still re-walk anchored fds.
    /// 中文：词法检查，拒绝 NUL 与 ".."，绝对路径必须位于根路径之下；真正的访问仍会从根 fd 逐级重走。
    pub fn relative(self: *Root, path: []const u8) ![]const u8 {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
        var rel = path;
        if (std.fs.path.isAbsolute(path)) {
            if (std.mem.eql(u8, self.path, "/")) {
                rel = path[1..];
            } else {
                // 前缀之后必须紧跟 '/'，防止 /root/thin2 被误判为位于 /root/thin 之下。
                if (!std.mem.startsWith(u8, path, self.path) or path.len <= self.path.len or path[self.path.len] != '/') return error.OutsideRoot;
                rel = path[self.path.len + 1 ..];
            }
        }
        var parts = std.mem.tokenizeScalar(u8, rel, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
        if (rel.len == 0 or rel[rel.len - 1] == '/') return error.InvalidPath;
        return rel;
    }

    /// 父目录 fd 加最后一段文件名：供 openat/renameat/unlinkat 等相对操作使用。
    pub const Parent = struct {
        /// 父目录的 dirfd，deinit 时关闭。
        fd: c_int,
        /// 最后一段文件名（以 0 结尾），由 allocator 持有。
        name: [:0]u8,
        /// 持有 name 的分配器。
        allocator: std.mem.Allocator,

        /// 关闭父目录 fd 并释放文件名。
        pub fn deinit(self: *Parent) void {
            closeFd(self.fd);
            self.allocator.free(self.name);
        }
    };

    /// 解析 path 的父目录，返回父目录 fd 与最后一段文件名；中间各段都用 O_NOFOLLOW 逐级打开。
    pub fn parent(self: *Root, path: []const u8) !Parent {
        const rel = try self.relative(path);
        // 用 "." 重新打开根目录得到独立 fd，之后逐段替换也不会关闭 self.dir。
        return self.walkParent(try openDirectory(self.dir.handle, "."), rel, .{});
    }

    pub fn readParent(self: *Root, path: []const u8) !Parent {
        return self.externalParent(path, .{});
    }

    const WalkOptions = struct {
        create_parents: bool = false,
        guard: ?FileGuard = null,
    };

    /// All file tools resolve paths the same way. Absolute names under the
    /// launch path still refer to the original project after a rename.
    fn externalParent(self: *Root, path: []const u8, options: WalkOptions) !Parent {
        if (path.len == 0 or path.len > 4096 or std.mem.findScalar(u8, path, 0) != null or path[path.len - 1] == '/') return error.InvalidPath;
        if (!std.fs.path.isAbsolute(path))
            return self.walkParent(try openDirectory(self.dir.handle, "."), path, options);
        const canonical: ?[]u8 = if (@import("builtin").os.tag == .macos) try native.systemPathForWalk(self.allocator, path) else null;
        defer if (canonical) |owned| self.allocator.free(owned);
        const absolute = canonical orelse path;
        if (self.projectSuffix(absolute)) |rel|
            return self.walkParent(try openDirectory(self.dir.handle, "."), rel, options);
        return self.walkParent(try openDirectory(std.c.AT.FDCWD, "/"), absolute[1..], options);
    }

    /// Ignore only separators and dots in the launch-path prefix. Never cancel
    /// '..': link/../file must still visit link and fail NOFOLLOW.
    fn projectSuffix(self: *const Root, path: []const u8) ?[]const u8 {
        var root_parts = std.mem.tokenizeScalar(u8, self.path, '/');
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (root_parts.next()) |wanted| {
            var part = parts.next() orelse return null;
            while (std.mem.eql(u8, part, ".")) part = parts.next() orelse return null;
            if (!std.mem.eql(u8, wanted, part)) return null;
        }
        return parts.rest(); // Preserve every remaining component for openat.
    }

    /// The second check receives the exact open file used for reading or
    /// observing the previous contents before an atomic replacement.
    pub const FileGuard = struct {
        context: *anyopaque,
        replacement: ?*Replacement = null,
        check_fn: *const fn (*anyopaque, Parent, ?c_int) anyerror!void,
        /// A mutating tool can reject a protected directory before descent or
        /// mkdirat, including components reached through an actual '..' walk.
        check_entry_fn: ?*const fn (*anyopaque, c_int, []const u8, bool) anyerror!void = null,
        /// The policy may consult other, private files. Its I/O failure is not
        /// a failed open of the requested target and must not be labelled as such.
        failed: ?*bool = null,

        fn checkEntry(self: FileGuard, dir: c_int, name: []const u8, leaf: bool) !void {
            const check_fn = self.check_entry_fn orelse return;
            errdefer if (self.failed) |out| {
                out.* = true;
            };
            try check_fn(self.context, dir, name, leaf);
        }

        fn check(self: FileGuard, parent_: Parent, fd: ?c_int) !void {
            errdefer if (self.failed) |out| {
                out.* = true;
            };
            try self.check_fn(self.context, parent_, fd);
        }
    };

    pub const ReadGuard = FileGuard;

    /// Consumes an independent directory fd, closing it on every failure.
    fn walkParent(self: *Root, owned_fd: c_int, rel: []const u8, options: WalkOptions) !Parent {
        var fd = owned_fd;
        errdefer closeFd(fd);
        // Reject invalid leaves before a write can create any directories.
        if (options.create_parents) {
            const leaf = std.fs.path.basename(rel);
            if (std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.InvalidPath;
        }
        var parts = std.mem.tokenizeScalar(u8, rel, '/');
        var current = parts.next() orelse return error.InvalidPath;
        // 中间段逐级 openat 成子目录 fd；"." 段直接跳过。最后一段只是文件名，不在此打开。
        while (parts.next()) |next| {
            if (!std.mem.eql(u8, current, ".")) {
                if (options.guard) |guard| try guard.checkEntry(fd, current, false);
                const z = try self.allocator.dupeSentinel(u8, current, 0);
                defer self.allocator.free(z);
                const child = openDirectory(fd, z) catch |err| blk: {
                    if (!options.create_parents or err != error.FileNotFound) return err;
                    if (std.c.mkdirat(fd, z, 0o700) != 0 and errno() != .EXIST) return osError();
                    break :blk try openDirectory(fd, z);
                };
                closeFd(fd);
                fd = child;
            }
            current = next;
        }
        // 最终文件名不能是 "."，否则无法指向一个普通文件。
        if (std.mem.eql(u8, current, ".") or std.mem.eql(u8, current, "..")) return error.InvalidPath;
        if (options.guard) |guard| try guard.checkEntry(fd, current, true);
        return .{ .fd = fd, .name = try self.allocator.dupeSentinel(u8, current, 0), .allocator = self.allocator };
    }

    /// Complete bounded binary snapshot from one anchored regular-file fd.
    /// Never truncates; metadata checks detect ordinary concurrent mutation (not a lock).
    pub fn readBinary(self: *Root, allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
        return self.readBinaryGuarded(allocator, path, limit, null);
    }

    pub fn readBinaryGuarded(self: *Root, allocator: std.mem.Allocator, path: []const u8, limit: ?usize, guard: ?FileGuard) ![]u8 {
        const fd = try self.openRead(path, .rooted, guard);
        defer closeFd(fd);
        return self.readOpenedBinary(allocator, fd, limit);
    }

    /// Borrowed fd; callers retain ownership. No path rewalk after policy checks.
    pub fn readOpenedBinary(self: *Root, allocator: std.mem.Allocator, fd: c_int, limit: ?usize) ![]u8 {
        const file = fileFromFd(fd);
        const before = try file.stat(self.io);
        if (before.kind != .file) return error.NotRegularFile;
        if (limit) |bound| if (before.size > bound) return error.FileTooLarge;
        const data = try allocator.alloc(u8, @intCast(before.size));
        errdefer allocator.free(data);
        if (try file.readPositionalAll(self.io, data, 0) != data.len) return error.FileChanged;
        var extra: [1]u8 = undefined;
        if (try file.readPositionalAll(self.io, &extra, before.size) != 0) return error.FileChanged;
        const after = try file.stat(self.io);
        if (before.size != after.size or before.inode != after.inode or before.kind != after.kind or
            before.nlink != after.nlink or !std.meta.eql(before.permissions, after.permissions) or
            !std.meta.eql(before.mtime, after.mtime) or !std.meta.eql(before.ctime, after.ctime)) return error.FileChanged;
        return data;
    }

    /// 从 offset 附近读取最多 limit 字节的 UTF-8 文本。字符内部的起点最多向前
    /// 对齐 3 字节，返回真实 offset；末尾按完整字符截断，非法文本仍然拒绝。
    pub fn read(self: *Root, allocator: std.mem.Allocator, path: []const u8, offset: u64, limit: usize) !ReadResult {
        const fd = try self.openRead(path, .rooted, null);
        defer closeFd(fd);
        return self.readOpenedText(allocator, fd, offset, limit);
    }

    /// Explicit opt-in for text reads outside the project.
    pub fn readExternal(self: *Root, allocator: std.mem.Allocator, path: []const u8, offset: u64, limit: usize) !ReadResult {
        return self.readExternalGuarded(allocator, path, offset, limit, null);
    }

    pub fn readExternalGuarded(self: *Root, allocator: std.mem.Allocator, path: []const u8, offset: u64, limit: usize, guard: ?FileGuard) !ReadResult {
        const fd = try self.openRead(path, .external, guard);
        defer closeFd(fd);
        return self.readOpenedText(allocator, fd, offset, limit);
    }

    pub const ReadScope = enum {
        rooted,
        external,

        pub const external_text: ReadScope = .external;
    };

    /// Return the checked leaf fd to its single owner. Parent metadata and leaf
    /// policy are checked in the same order for both text and binary readers.
    pub fn openRead(self: *Root, path: []const u8, mode: ReadScope, guard: ?FileGuard) !c_int {
        var p = switch (mode) {
            .rooted => try self.parent(path),
            .external => try self.externalParent(path, .{ .guard = guard }),
        };
        defer p.deinit();
        if (guard) |policy| try policy.check(p, null);
        // NOFOLLOW 拒绝符号链接；NONBLOCK 保证 FIFO 等特殊文件不会让 open 挂起。
        const fd = openAt(p.fd, p.name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
        if (fd < 0) return osError();
        errdefer closeFd(fd);
        if (guard) |policy| try policy.check(p, fd);
        return fd;
    }

    pub fn readOpenedText(self: *Root, allocator: std.mem.Allocator, fd: c_int, offset: u64, limit: usize) !ReadResult {
        const file = fileFromFd(fd);
        // 基于已打开的 fd 做 stat，而不是按路径重新查找，避免读取前后被替换（TOCTOU）。
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.NotRegularFile;
        if (offset > stat.size or offset > std.math.maxInt(i64)) return error.InvalidOffset;

        // One bounded read includes up to 3 lookbehind bytes and 3 lookahead
        // bytes. Alignment and validation use the same fd and byte buffer.
        const before: usize = @intCast(@min(offset, 3));
        const window_offset = offset - before;
        const available = stat.size - window_offset;
        const wanted = std.math.add(u64, @intCast(limit), before + 3) catch available;
        const count = std.math.cast(usize, @min(available, wanted)) orelse return error.FileTooLarge;
        const buffer = try allocator.alloc(u8, count);
        defer allocator.free(buffer);

        // 读到的字节数与 stat 不符，说明文件在读取过程中被修改。
        const n = try file.readPositionalAll(self.io, buffer, window_offset);
        if (n != count) return error.FileChanged;
        var start = before;
        if (start < n) {
            while (start > 0 and buffer[start] & 0xc0 == 0x80) start -= 1;
            const width = std.unicode.utf8ByteSequenceLength(buffer[start]) catch return error.InvalidUtf8;
            // A stray continuation byte must not attach to an earlier ASCII or
            // already-complete character. Never skip malformed bytes forward.
            if (width <= before - start) return error.InvalidUtf8;
            if (start < before) {
                if (width > n - start) return error.InvalidUtf8;
                try validateText(buffer[start..][0..width]);
            }
        }
        const text = buffer[start..n];
        const actual_offset = window_offset + start;

        // 逐个 UTF-8 字符校验并累加；超过 limit 的字符不返回。若第一个字符本身就超限，说明 limit 太小。
        var end: usize = 0;
        while (end < @min(limit, text.len)) {
            const width = std.unicode.utf8ByteSequenceLength(text[end]) catch return error.InvalidUtf8;
            if (width > text.len - end) return error.InvalidUtf8;
            try validateText(text[end..][0..width]);
            if (width > limit - end) {
                if (end == 0 and limit != 0) return error.ReadLimitTooSmall;
                break;
            }
            end += width;
        }

        // truncated 表示返回的结束位置仍未到文件末尾。
        return .{ .data = try allocator.dupe(u8, text[0..end]), .offset = actual_offset, .total_bytes = stat.size, .truncated = actual_offset + end < stat.size };
    }
    /// 以默认权限原子写入文本文件；overwrite 为 false 时目标已存在则失败。
    pub fn write(self: *Root, path: []const u8, content: []const u8, overwrite: bool) !void {
        try self.writeMode(path, content, overwrite, null);
    }

    /// Explicit mode is used by Memory; ordinary writes retain rwx bits only.
    /// 中文：原子写入流程：先写同目录临时文件，再 rename 覆盖或 linkat 仅在不存在时创建，目标文件要么是旧内容要么是完整新内容。
    pub fn writeMode(self: *Root, path: []const u8, content: []const u8, overwrite: bool, forced_mode: ?u32) !void {
        try self.writeImpl(path, "", content, overwrite, forced_mode, null, false);
    }

    /// Atomic private text record. The host supplies a fixed format tag; the
    /// body still goes through the ordinary text validation before any write.
    pub fn writeTaggedText(self: *Root, path: []const u8, comptime tag: []const u8, content: []const u8, overwrite: bool) !void {
        try self.writeImpl(path, tag, content, overwrite, 0o600, null, false);
    }

    /// Optional line diff uses the SAME anchored old fd, before any mutation.
    /// This is a snapshot observation, not a lock/CAS against external writers.
    /// Stats allocation/read/complexity failure stays unknown, not write failure.
    pub fn writeObserved(self: *Root, path: []const u8, content: []const u8, overwrite: bool, create_parents: bool) !?line_stats.Changes {
        var changes: ?line_stats.Changes = null;
        try self.writeImpl(path, "", content, overwrite, null, &changes, create_parents);
        return changes; // Value only: no fallible work after rename/link commit.
    }

    /// Tool-only opt-in. The guard checks the exact parent and the same old
    /// file descriptor used for line statistics before atomic publication.
    pub fn writeExternalObserved(self: *Root, path: []const u8, content: []const u8, overwrite: bool, create_parents: bool, guard: FileGuard) !?line_stats.Changes {
        try validateText(content);
        var p = try self.externalParent(path, .{ .create_parents = create_parents, .guard = guard });
        defer p.deinit();
        var changes: ?line_stats.Changes = null;
        try self.writeAt(p, "", content, overwrite, null, &changes, guard);
        return changes;
    }

    fn observeChanges(self: *Root, old: c_int, size: u64, content: []const u8) !?line_stats.Changes {
        if (size > line_stats.max_bytes or content.len > line_stats.max_bytes) return null;
        const before = self.allocator.alloc(u8, @intCast(size)) catch return null;
        defer self.allocator.free(before);
        const n = fileFromFd(old).readPositionalAll(self.io, before, 0) catch |err| {
            if (err == error.Canceled) return err;
            return null;
        };
        if (n != before.len) return null;
        validateText(before) catch return null;
        return line_stats.compare(self.allocator, before, content) catch null;
    }

    fn writeImpl(self: *Root, path: []const u8, tag: []const u8, content: []const u8, overwrite: bool, forced_mode: ?u32, observed: ?*?line_stats.Changes, create_parents: bool) !void {
        // 先校验文本，避免写入临时文件后才发现内容非法。
        try validateText(content);
        const rel = try self.relative(path);
        if (std.mem.eql(u8, std.fs.path.basename(rel), ".")) return error.InvalidPath;
        var p = try self.walkParent(try openDirectory(self.dir.handle, "."), rel, .{ .create_parents = create_parents });
        defer p.deinit();
        try self.writeAt(p, tag, content, overwrite, forced_mode, observed, null);
    }

    fn writeAt(self: *Root, p: Parent, tag: []const u8, content: []const u8, overwrite: bool, forced_mode: ?u32, observed: ?*?line_stats.Changes, guard: ?FileGuard) !void {
        if (guard) |policy| try policy.check(p, null);
        const replacement = if (guard) |policy| policy.replacement else null;

        // 默认权限 0600；覆盖已有文件时沿用其权限位，除非调用方显式指定 forced_mode（例如 Memory）。
        var mode: u32 = forced_mode orelse 0o600;
        // 检查目标是否已存在：存在且不允许覆盖则报错；errno 为 ENOENT(2) 时目标不存在，可以继续创建。
        const old = openAt(p.fd, p.name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
        if (old >= 0) {
            defer closeFd(old);
            if (guard) |policy| try policy.check(p, old);
            if (!overwrite) return error.PathAlreadyExists;
            const stat = try fileFromFd(old).stat(self.io);
            if (stat.kind != .file) return error.NotRegularFile;
            if (replacement) |change| {
                if (change.expected == null) return error.ReadFileBeforeReplacing;
            }
            if (forced_mode == null) mode = stat.permissions.toMode() & 0o777;
            if (observed) |out| out.* = try self.observeChanges(old, stat.size, content);
        } else {
            if (errno() != .NOENT) return osError();
            if (overwrite and replacement != null and replacement.?.expected != null) return error.FileChanged;
            if (observed) |out| out.* = .{ .added = line_stats.count(content) };
        }

        // 临时文件名形如 .thin-tmp-<32 位十六进制随机数>，80 字节缓冲区足够容纳。
        var name_buffer: [80]u8 = undefined;
        var temp_fd: c_int = -1;
        var name: [:0]u8 = undefined;
        // 临时文件与目标位于同一目录，保证之后的 rename/linkat 不跨文件系统。最多尝试 128 次，仅 EEXIST(17) 时重试。
        for (0..128) |_| {
            var random: [16]u8 = undefined;
            try self.io.randomSecure(&random);
            const hex = std.fmt.bytesToHex(random, .lower);
            name = try std.fmt.bufPrintSentinel(&name_buffer, ".thin-tmp-{s}", .{hex}, 0);
            temp_fd = openAt(p.fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
            if (temp_fd >= 0) break;
            if (errno() != .EXIST) return osError();
        }
        if (temp_fd < 0) return error.TempNameExhausted;

        // defer 为后进先出：先 unlink 临时名，再关闭 fd。rename 成功后临时名已不存在，unlink 失败被忽略。
        defer closeFd(temp_fd);
        var cleanup = true;
        defer if (cleanup and (sameObjectAt(temp_fd, p.fd, name) catch false)) {
            _ = std.c.unlinkat(p.fd, name, 0);
        };

        const file = fileFromFd(temp_fd);
        if (tag.len != 0) try file.writePositionalAll(self.io, tag, 0);
        try file.writePositionalAll(self.io, content, tag.len);

        // 临时文件以 0600 创建，内容写完后才设为目标权限，避免写入期间权限过宽。
        const permissions = std.math.cast(std.c.mode_t, mode) orelse return error.InvalidFileMode;
        if (std.c.fchmod(temp_fd, permissions) != 0) return osError();

        // rename 原子替换目标：读者要么看到旧文件，要么看到新文件。
        // Cooperating writers lock just the publication window. Other editors
        // are detected up to the last check, not locked out of the filesystem.
        if (replacement != null and old >= 0) {
            if (!try tryPublicationLock(self.io, p.fd)) return error.FileBusy;
            defer _ = flock(p.fd, LOCK.UN);
            const current = openAt(p.fd, p.name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
            if (current < 0) return if (errno() == .NOENT) error.FileChanged else osError();
            defer closeFd(current);
            try guard.?.check(p, current);
            try replacement.?.expected.?.check(self.io, current);
            if (!try sameObjectAt(temp_fd, p.fd, name)) return error.IdentityChanged;
            if (!try sameObjectAt(current, p.fd, p.name)) return error.FileChanged;
            if (std.c.renameat(p.fd, name, p.fd, p.name) != 0) return osError();
            cleanup = false;
        } else if (overwrite and replacement == null) {
            if (!try sameObjectAt(temp_fd, p.fd, name)) return error.IdentityChanged;
            if (std.c.renameat(p.fd, name, p.fd, p.name) != 0) return osError();
            cleanup = false;
        } else {
            // Atomic create-if-absent. Never stat-then-rename without NOREPLACE.
            // 中文：linkat 在目标已存在时返回 EEXIST，因此不存在先检查后创建的竞争窗口。
            if (!try sameObjectAt(temp_fd, p.fd, name)) return error.IdentityChanged;
            if (std.c.linkat(p.fd, name, p.fd, p.name, 0) != 0) return osError();
            if (sameObjectAt(temp_fd, p.fd, name) catch false) {
                cleanup = std.c.unlinkat(p.fd, name, 0) != 0;
            }
        }
        if (replacement) |change| {
            // A metadata failure after commit cannot turn success into a retry.
            change.published = Revision.capture(self.io, temp_fd) catch null;
            if (change.published) |*revision| revision.observe(content);
        }
    }
};

// 测试辅助：取得 TmpDir 的规范路径，并以它打开 Root。

// 测试：读写、范围读取、UTF-8 边界、覆盖失败与权限保留。

// libc 的 mkfifoat，测试用它在根目录下创建 FIFO，验证非普通文件会被拒绝且不阻塞。

// 测试：拒绝路径穿越、符号链接、目录与 FIFO，且不会阻塞。
