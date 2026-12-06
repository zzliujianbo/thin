//! Worker-only quota storage. Writers merge under a fixed, independent lock
//! inode. A Lease covers one local transaction, never the provider request.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const quota = @import("../core/quota.zig");
const Cancellation = @import("../core/protocol.zig").Cancellation;
const Id = @import("../core/providers.zig").Id;

pub const interval_ms: u64 = 60_000;
pub const Digest = [32]u8;
pub const filename = "quota.json";
pub const backup_name = "quota.unsupported.json";
pub const max_bytes = 1024 * 1024;
const metadata = @import("../platform/metadata.zig");
const json = @import("../util/json.zig");

pub fn account(id: Id, opaque_identity: []const u8) Digest {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("thin/quota/v1\x00");
    hash.update(id.slug());
    hash.update("\x00");
    hash.update(opaque_identity);
    return hash.finalResult();
}

pub const Record = struct {
    attempt_ms: u64,
    view: quota.View,
    retry_after_cooldown: bool = false,
    // A fresh nonce, rather than wall time, fences delayed completions even
    // after clock rollback or cache reconstruction.
    claim: ?[16]u8 = null,
};

extern "c" fn geteuid() c_uint;

pub fn valid(view: quota.View, id: Id) bool {
    if (view.provider != id or view.status == .loading or view.status == .unsupported) return false;
    if (view.updated_unix) |unix| if (unix < 0) return false;
    inline for (.{ "cny", "usd" }) |name| if (@field(view, name)) |amount| {
        if (amount.len > amount.bytes.len) return false;
        const canonical = quota.Amount.parse(amount.text()) catch return false;
        // Require zero padding, too: no hidden bytes are admitted or relayed.
        if (!std.meta.eql(canonical, amount)) return false;
    };
    inline for (.{ "primary", "secondary", "monthly" }) |name| if (@field(view, name)) |window| {
        if (window.used_percent > 100 or (window.reset_unix orelse 0) < 0) return false;
    };
    return true;
}

fn privateStat(fd: c_int) !metadata.Metadata {
    const stat = try metadata.statFd(fd);
    if (stat.mode & std.c.S.IFMT != std.c.S.IFREG or stat.uid != geteuid() or
        stat.mode & 0o7077 != 0 or stat.nlink != 1) return error.UnsafeQuotaFile;
    return stat;
}

fn openPrivate(dir: c_int, name: [*:0]const u8) !c_int {
    const fd = fs.openAt(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (fd < 0) return fs.osError();
    errdefer fs.closeFd(fd);
    _ = try privateStat(fd);
    return fd;
}

fn readBytes(a: std.mem.Allocator, io: std.Io, fd: c_int, limit: usize) ![]u8 {
    const file = fs.fileFromFd(fd);
    const before = try file.stat(io);
    if (before.size > limit) return error.FileTooLarge;
    const bytes = try a.alloc(u8, @intCast(before.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.FileChanged;
    const after = try file.stat(io);
    if (before.size != after.size or !std.meta.eql(before.ctime, after.ctime)) return error.FileChanged;
    return bytes;
}

pub const Lease = struct {
    root: fs.Root, // borrowed for the transaction
    fd: c_int,
    hex: [64]u8,
    arena: std.heap.ArenaAllocator,
    accounts: ?json.Value = null,
    unsupported: ?[]const u8 = null,

    pub fn open(parent: fs.Root, key: Digest, cancel: *const Cancellation) !Lease {
        if (cancel.isRequested()) return error.Canceled;
        const dir = try metadata.statFd(parent.dir.handle);
        if (dir.uid != geteuid() or dir.mode & 0o022 != 0) return error.UnsafeQuotaDirectory;
        const fd = fs.openAt(parent.dir.handle, "quota.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0o600);
        if (fd < 0) return fs.osError();
        errdefer fs.closeFd(fd);
        const lock = try privateStat(fd);
        if (lock.mode & 0o777 != 0o600 or lock.size != 0) return error.UnsafeQuotaFile;
        const start = std.Io.Clock.awake.now(parent.io);
        while (true) {
            if (cancel.isRequested()) return error.Canceled;
            if (fs.flock(fd, fs.LOCK.EX | fs.LOCK.NB) == 0) break;
            const err = fs.errno();
            if (err != .AGAIN and err != .INTR) return fs.osError();
            if (start.untilNow(parent.io, .awake).toMilliseconds() >= 1000) return error.QuotaBusy;
            try std.Io.sleep(parent.io, .fromMilliseconds(10), .awake);
        }
        if (!try fs.sameObjectAt(fd, parent.dir.handle, "quota.lock")) return error.FileChanged;
        return .{ .root = parent, .fd = fd, .hex = std.fmt.bytesToHex(key, .lower), .arena = .init(parent.allocator) };
    }

    pub fn close(self: *Lease) void {
        fs.closeFd(self.fd);
        self.arena.deinit();
        self.* = undefined;
    }

    fn entries(self: *Lease) !*json.Value {
        if (self.accounts == null) {
            const a = self.arena.allocator();
            self.accounts = blk: {
                const fd = openPrivate(self.root.dir.handle, filename) catch |err| switch (err) {
                    error.FileNotFound => break :blk json.object(a),
                    else => return err,
                };
                defer fs.closeFd(fd);
                const bytes = try readBytes(a, self.root.io, fd, max_bytes);
                // Keep every other account's numeric tokens exact on merge.
                const doc = std.json.parseFromSliceLeaky(json.Value, a, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.InvalidQuotaDocument,
                };
                const version = json.get(doc, "version") orelse return error.InvalidQuotaDocument;
                const n = json.valueU64(version) orelse return error.InvalidQuotaDocument;
                if (n == 0) return error.InvalidQuotaDocument;
                if (n != 1) {
                    self.unsupported = bytes;
                    return error.UnsupportedQuotaVersion;
                }
                const accounts = json.get(doc, "accounts") orelse return error.InvalidQuotaDocument;
                if (accounts != .object or doc.object.count() != 2) return error.InvalidQuotaDocument;
                for (accounts.object.keys()) |key| {
                    if (key.len != 64) return error.InvalidQuotaDocument;
                    for (key) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return error.InvalidQuotaDocument;
                }
                break :blk accounts;
            };
        }
        return &self.accounts.?;
    }

    pub fn current(self: *Lease, id: Id) !?Record {
        const value = (try self.entries()).object.get(&self.hex) orelse return null;
        const record = std.json.parseFromValueLeaky(Record, self.arena.allocator(), value, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidQuotaCache,
        };
        if (!valid(record.view, id)) return error.InvalidQuotaCache;
        return record;
    }

    pub fn load(self: *Lease, id: Id) !?Record {
        if (try self.current(id)) |found| return found;
        // Lazy, exact-key migration only. Never scan HOME or wait for an old
        // binary's network-held directory flock under the shared lock.
        var buf: [80]u8 = undefined;
        const parent = self.root.dir.handle;
        const name = try std.fmt.bufPrintSentinel(&buf, "quota-v1-{s}", .{self.hex}, 0);
        const dir = fs.openDirectory(parent, name) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer fs.closeFd(dir);
        const stat = try metadata.statFd(dir);
        if (stat.uid != geteuid() or stat.mode & 0o077 != 0) return error.UnsafeQuotaDirectory;
        if (fs.flock(dir, fs.LOCK.EX | fs.LOCK.NB) != 0) return error.QuotaBusy;
        const fd = openPrivate(dir, "state.json") catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer fs.closeFd(fd);
        const a = self.arena.allocator();
        const bytes = try readBytes(a, self.root.io, fd, 8192);
        const Old = struct { attempt_ms: u64, view: quota.View, retry_after_cooldown: bool = false };
        const old = std.json.parseFromSliceLeaky(Old, a, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidQuotaCache,
        };
        if (!valid(old.view, id)) return error.InvalidQuotaCache;
        const record: Record = .{ .attempt_ms = old.attempt_ms, .view = old.view, .retry_after_cooldown = old.retry_after_cooldown };
        try self.save(record);
        // Cleanup is optional *after* atomic publication. Never remove a
        // replaced name, recursively remove a directory, or touch conflicts.
        if ((fs.sameObjectAt(fd, dir, "state.json") catch false) and std.c.unlinkat(dir, "state.json", 0) == 0 and
            (fs.sameObjectAt(dir, parent, name) catch false)) _ = std.c.unlinkat(parent, name, std.c.AT.REMOVEDIR);
        return record;
    }

    // Only the admission path can rebuild. A late publication must never
    // migrate an incompatible cache. Keep one exact, private backup, using
    // no-replace; an identical backup permits recovery after interruption.
    pub fn archiveUnsupported(self: *Lease) !void {
        const bytes = self.unsupported orelse return error.InvalidQuotaDocument;
        self.root.writeMode(backup_name, bytes, false, 0o600) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const fd = try openPrivate(self.root.dir.handle, backup_name);
        defer fs.closeFd(fd);
        const snapshot = try readBytes(self.arena.allocator(), self.root.io, fd, max_bytes);
        if (!std.mem.eql(u8, bytes, snapshot)) return error.QuotaBackupConflict;
        if (std.c.fsync(fd) != 0 or std.c.fsync(self.root.dir.handle) != 0) return fs.osError();
        self.accounts = json.object(self.arena.allocator());
        self.unsupported = null;
    }

    pub fn save(self: *Lease, record: Record) !void {
        const accounts = try self.entries();
        const a = self.arena.allocator();
        try json.put(a, accounts, &self.hex, try json.parse(a, try std.json.Stringify.valueAlloc(a, record, .{})));
        var doc = json.object(a);
        try json.put(a, &doc, "version", .{ .integer = 1 });
        try json.put(a, &doc, "accounts", accounts.*);
        const bytes = try json.encode(a, doc);
        if (bytes.len > max_bytes) return error.FileTooLarge;
        try self.root.writeMode(filename, bytes, true, 0o600);
    }
};
