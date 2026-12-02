//! Worker-only, per-account admission. The lock is on an independently opened
//! directory inode, not on the JSON file that gets atomically replaced. A slow
//! billing service can never hold the config/metadata or another account's lock.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const quota = @import("../core/quota.zig");
const Cancellation = @import("../core/protocol.zig").Cancellation;
const Id = @import("../core/providers.zig").Id;

pub const interval_ms: u64 = 60_000;
pub const Digest = [32]u8;
const filename = "state.json";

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
    // Only set while conservatively replacing an unreadable prior attempt.
    retry_after_cooldown: bool = false,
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

pub const Lease = struct {
    root: fs.Root,

    pub fn open(parent: fs.Root, key: Digest, cancel: *const Cancellation) !Lease {
        const hex = std.fmt.bytesToHex(key, .lower);
        var buf: [80]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, "quota-v1-{s}", .{hex}, 0);
        if (std.c.mkdirat(parent.dir.handle, name, 0o700) != 0 and fs.errno() != .EXIST) return fs.osError();
        const fd = try fs.openDirectory(parent.dir.handle, name);
        errdefer fs.closeFd(fd);
        const stat = try @import("../platform/metadata.zig").statFd(fd);
        if (stat.uid != geteuid() or stat.mode & 0o077 != 0) return error.UnsafeQuotaDirectory;
        // A competing worker either publishes its GET result or releases the
        // lock on exit; the attempt was committed BEFORE the request. Bound the
        // wait even if the process (or wall clock) is suspended.
        const start = std.Io.Clock.awake.now(parent.io);
        while (true) {
            if (cancel.isRequested()) return error.Canceled;
            if (fs.flock(fd, fs.LOCK.EX | fs.LOCK.NB) == 0) break;
            const err = fs.errno();
            if (err != .AGAIN and err != .INTR) return fs.osError();
            if (start.untilNow(parent.io, .awake).toMilliseconds() >= 6000) return error.QuotaBusy;
            try std.Io.sleep(parent.io, .fromMilliseconds(25), .awake);
        }
        return .{ .root = .{ .allocator = parent.allocator, .io = parent.io, .dir = .{ .handle = fd }, .path = try std.fs.path.join(parent.allocator, &.{ parent.path, name }) } };
    }

    pub fn close(self: *Lease) void {
        self.root.deinit();
    }

    pub fn load(self: *Lease, id: Id) !?Record {
        const a = self.root.allocator;
        const bytes = self.root.readBinary(a, filename, 8192) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer a.free(bytes);
        const parsed = std.json.parseFromSlice(Record, a, bytes, .{}) catch |err| switch (err) {
            error.SyntaxError, error.UnexpectedEndOfInput, error.UnexpectedToken, error.InvalidNumber, error.InvalidCharacter, error.Overflow, error.InvalidEnumTag, error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch => return error.InvalidQuotaCache,
            else => return err,
        };
        defer parsed.deinit();
        if (!valid(parsed.value.view, id)) return error.InvalidQuotaCache;
        return parsed.value;
    }

    pub fn save(self: *Lease, record: Record) !void {
        const bytes = try std.json.Stringify.valueAlloc(self.root.allocator, record, .{});
        defer self.root.allocator.free(bytes);
        try self.root.writeMode(filename, bytes, true, 0o600);
    }
};
