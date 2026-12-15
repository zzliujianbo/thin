//! Optional spill storage for foreground command output. One live owner; no path lookup.
const std = @import("std");
const builtin = @import("builtin");
const meta = @import("../platform/metadata.zig");

const max_key_bytes = @import("../core/config.zig").max_api_key_bytes;
const overlap = max_key_bytes - 1;
const stream_cap = 256 * 1024;
const evidence_cap = stream_cap + overlap;
const scan_step = 32 * 1024;
const page_cap = 16 * 1024;
const pages = std.heap.page_allocator;

pub const Stream = enum { stdout, stderr };
/// Matches contiguous credential bytes of length 1..config.max_api_key_bytes.
/// Bind a stable credential set before starting the command for whole-stream
/// coverage, including data subsequently discarded. Published references belong
/// to one guard and generation; neither the command nor discarded bytes can be
/// rechecked for credentials registered later.
pub const Guard = struct {
    context: *anyopaque,
    contains_fn: *const fn (*anyopaque, []const u8) bool,

    revision: *const std.atomic.Value(u64),
    generation: u64,

    fn sameBinding(self: Guard, other: Guard) bool {
        return self.context == other.context and self.contains_fn == other.contains_fn and
            self.revision == other.revision and self.generation == other.generation;
    }

    fn current(self: Guard) bool {
        return self.generation == self.revision.load(.acquire);
    }

    fn contains(self: Guard, bytes: []const u8) bool {
        return self.contains_fn(self.context, bytes);
    }
};
pub const Ref = struct { id: [32]u8, stdout_bytes: usize, stderr_bytes: usize };
/// Caller owns `bytes` in the allocator passed to read. Offsets count raw bytes.
pub const Page = struct { bytes: []u8, stored_bytes: usize, next_offset: ?usize };

const Prefix = struct {
    buf: []u8 = &.{},
    len: usize = 0,
    // Only allocated after the retained evidence is full. Accumulate a block
    // between scans even if the pipe reader feeds us one byte at a time.
    window: []u8 = &.{},
    pending: usize = 0,
    failed: bool = false,

    fn discard(self: *Prefix, a: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.buf[0..self.len]);
        a.free(self.buf);
        std.crypto.secureZero(u8, self.window);
        a.free(self.window);
        self.* = .{};
    }

    fn reject(self: *Prefix, a: std.mem.Allocator) void {
        self.discard(a);
        self.failed = true;
    }

    fn add(self: *Prefix, a: std.mem.Allocator, bytes: []const u8, bound: ?Guard) void {
        if (self.failed or bytes.len == 0) return;
        if (bound == null and bytes.len > (stream_cap -| self.len)) return self.reject(a);
        const take = @min(bytes.len, evidence_cap - self.len);
        const needed = self.len + take;
        if (needed > self.buf.len) {
            // Don't realloc plaintext: the allocator could move/free the old
            // buffer without wiping it. Normal short output starts small.
            const capacity = @min(evidence_cap, @max(needed, self.buf.len * 2, 512));
            const next = a.alloc(u8, capacity) catch return self.reject(a);
            @memcpy(next[0..self.len], self.buf[0..self.len]);
            std.crypto.secureZero(u8, self.buf[0..self.len]);
            a.free(self.buf);
            self.buf = next;
        }
        @memcpy(self.buf[self.len..needed], bytes[0..take]);
        self.len = needed;
        var rest = bytes[take..];
        if (rest.len == 0) return;
        const guard = bound orelse return self.reject(a);
        if (self.window.len == 0) {
            if (guard.contains(self.buf[0..self.len])) return self.reject(a);
            self.window = a.alloc(u8, overlap + scan_step) catch return self.reject(a);
            @memcpy(self.window[0..overlap], self.buf[self.len - overlap .. self.len]);
            self.pending = overlap;
        }
        while (rest.len != 0) {
            const n = @min(rest.len, self.window.len - self.pending);
            @memcpy(self.window[self.pending..][0..n], rest[0..n]);
            self.pending += n;
            rest = rest[n..];
            if (self.pending == self.window.len) {
                if (guard.contains(self.window)) return self.reject(a);
                @memmove(self.window[0..overlap], self.window[scan_step..]);
                std.crypto.secureZero(u8, self.window[overlap..]);
                self.pending = overlap;
            }
        }
    }

    fn permits(self: *const Prefix, bound: ?Guard, current: Guard) bool {
        if (self.failed or (self.len > stream_cap and bound == null)) return false;
        const evidence = self.buf[0..self.len];
        if (current.contains(evidence)) return false;
        if (bound) |g| {
            if (!g.current()) return false; // Discarded windows cannot be rescanned after key registration.
            if (!g.sameBinding(current)) {
                // A different guard cannot certify windows already discarded.
                if (self.window.len != 0 or g.contains(evidence)) return false;
            }
            if (self.pending > overlap and g.contains(self.window[0..self.pending])) return false;
        }
        return true;
    }
};

pub const Capture = struct {
    /// Borrowed; bind once before the first add, keep valid through save.
    guard: ?Guard = null,
    stdout: Prefix = .{},
    stderr: Prefix = .{},

    pub fn add(self: *Capture, stream: Stream, bytes: []const u8) void {
        switch (stream) {
            .stdout => self.stdout.add(pages, bytes, self.guard),
            .stderr => self.stderr.add(pages, bytes, self.guard),
        }
    }

    pub fn deinit(self: *Capture) void {
        self.stdout.discard(pages);
        self.stderr.discard(pages);
        self.guard = null;
    }
};

// The file contains stdout evidence followed by stderr evidence. Their private
// lengths include lookahead; the public Ref never includes it.
const Entry = struct { ref: Ref, fd: c_int, out_len: usize, err_len: usize, guard: Guard };
fn file(fd: c_int) std.Io.File {
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}
fn close(fd: c_int) void {
    _ = std.c.close(fd);
}
fn randomId(io: std.Io) ![32]u8 {
    var entropy: [16]u8 = undefined;
    try io.randomSecure(&entropy);
    return std.fmt.bytesToHex(entropy, .lower);
}

fn tempFileName(id: [32]u8) [32:0]u8 {
    // openat and unlinkat need a trailing NUL beyond the 32 hex digits.
    var leaf: [id.len:0]u8 = @splat(0);
    @memcpy(&leaf, &id);
    return leaf;
}

extern "c" fn confstr(name: c_int, buffer: [*]u8, size: usize) usize;

fn privateFd(io: std.Io) !c_int {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            const rc = linux.memfd_create("thin-output", linux.MFD.CLOEXEC);
            if (linux.errno(rc) != .SUCCESS) return error.StorageUnavailable;
            return @intCast(rc);
        },
        .macos => {
            // Darwin has no memfd. Ask libc for the OS-managed per-user temp
            // dir, never TMPDIR, /tmp, the project, HOME, or a caller's path.
            var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = confstr(65537, &path, path.len); // _CS_DARWIN_USER_TEMP_DIR
            if (n < 2 or n > path.len) return error.StorageUnavailable;
            const dir = try meta.openDirectoryPath(pages, path[0 .. n - 1]);
            defer close(dir);
            const st = try meta.statFd(dir);
            if (st.uid != std.c.getuid() or st.mode & 0o077 != 0) return error.StorageUnavailable;
            const leaf = tempFileName(try randomId(io));
            const fd = std.c.openat(dir, &leaf, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
            if (fd < 0) return error.StorageUnavailable;
            errdefer close(fd);
            while (std.c.unlinkat(dir, &leaf, 0) != 0) {
                if (std.c.errno(@as(c_int, -1)) != .INTR) return error.StorageUnavailable;
            }
            if ((try meta.statFd(fd)).nlink != 0) return error.StorageUnavailable;
            return fd; // No command bytes are written while the inode is named.
        },
        else => @compileError("output store requires Linux or macOS"),
    }
}

pub const Store = struct {
    entries: [32]Entry = undefined,
    start: usize = 0,
    len: usize = 0,

    fn find(self: *const Store, id: []const u8) ?Entry {
        if (id.len != 32) return null;
        for (0..self.len) |i| {
            const entry = self.entries[(self.start + i) % self.entries.len];
            if (std.mem.eql(u8, &entry.ref.id, id)) return entry;
        }
        return null;
    }

    pub fn deinit(self: *Store) void {
        for (0..self.len) |i| close(self.entries[(self.start + i) % self.entries.len].fd);
        self.* = .{};
    }

    /// Optional enrichment only. No allocator, entropy or I/O error escapes to
    /// the command, and failures never evict a previously published entry.
    pub fn save(self: *Store, io: std.Io, capture: *const Capture, guard: Guard) ?Ref {
        if (!capture.stdout.permits(capture.guard, guard) or !capture.stderr.permits(capture.guard, guard)) return null;
        const out = capture.stdout.buf[0..capture.stdout.len];
        const err = capture.stderr.buf[0..capture.stderr.len];
        if (out.len + err.len == 0) return null;
        const ref: Ref = .{ .id = randomId(io) catch return null, .stdout_bytes = @min(stream_cap, out.len), .stderr_bytes = @min(stream_cap, err.len) };
        if (self.find(&ref.id) != null) return null;
        const fd = privateFd(io) catch return null;
        var publish = false;
        defer if (!publish) close(fd);
        file(fd).writePositionalAll(io, out, 0) catch return null;
        file(fd).writePositionalAll(io, err, out.len) catch return null;
        if (!guard.current() or (capture.guard != null and !capture.guard.?.current())) return null;
        const slot = (self.start + self.len) % self.entries.len;
        if (self.len == self.entries.len) {
            close(self.entries[slot].fd);
            self.start = (self.start + 1) % self.entries.len;
        } else self.len += 1;
        self.entries[slot] = .{ .ref = ref, .fd = fd, .out_len = out.len, .err_len = err.len, .guard = guard };
        publish = true;
        return ref;
    }

    pub fn read(self: *Store, io: std.Io, a: std.mem.Allocator, id: []const u8, stream: Stream, offset: usize, limit: usize, guard: Guard) !Page {
        const entry = self.find(id) orelse return error.OutputNotFound;
        if (!entry.guard.sameBinding(guard) or !guard.current()) return error.SensitiveOutput;
        const out_len = entry.out_len;
        const err_len = entry.err_len;
        const stored = if (stream == .stdout) entry.ref.stdout_bytes else entry.ref.stderr_bytes;
        if (limit == 0) return error.InvalidLimit;
        if (offset > stored) return error.InvalidOffset;
        // Independent of the caller's (possibly long-lived) arena. A change
        // to the guard may revoke the whole reference, including other pages.
        const all = try pages.alloc(u8, out_len + err_len);
        defer {
            std.crypto.secureZero(u8, all);
            pages.free(all);
        }
        if (try file(entry.fd).readPositionalAll(io, all, 0) != all.len) return error.IncompleteOutput;
        if (guard.contains(all[0..out_len]) or guard.contains(all[out_len..]) or !guard.current()) return error.SensitiveOutput;
        const end = offset + @min(limit, page_cap, stored - offset);
        const base = if (stream == .stdout) @as(usize, 0) else out_len;
        return .{ .bytes = try a.dupe(u8, all[base + offset .. base + end]), .stored_bytes = stored, .next_offset = if (end < stored) end else null };
    }
};
