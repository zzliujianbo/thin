//! Derived, disposable project index. Only a current, anchored Markdown read
//! can supply text to the UI or the model. Index contents never supply prose.
const std = @import("std");
const mem = @import("memory.zig");
const records = @import("memory_record.zig");
const terms = @import("memory_terms.zig");
const fs = @import("../platform/filesystem.zig");
const Allocator = std.mem.Allocator;
const Hash = std.hash.Wyhash;
const max_cache = 16 * 1024 * 1024;
const format = "thin-memory-1 ";
const cache_name = ".index";

pub const Category = enum { preferences, project, architecture, environment, solutions, pitfalls, temporary };
pub fn category(key: []const u8) Category {
    const part = key[0 .. std.mem.findScalar(u8, key, '-') orelse key.len];
    return std.meta.stringToEnum(Category, part) orelse .project;
}
pub const State = enum { active, legacy, invalid };

pub const Doc = struct {
    key: []const u8,
    stamp: u64,
    size: u64,
    updated_ms: i64,
    created_ms: i64,
    kind: Category,
    state: State = .active,
    words: []const u64 = &.{},
    title: ?terms.Query = null,
    digest: u64 = 0,
    last_hit_ms: i64 = 0,

    pub fn stale(self: Doc, now: i64) bool {
        const days: i64 = switch (self.kind) {
            .environment => 30,
            .solutions, .pitfalls => 90,
            .temporary => 1,
            else => return false,
        };
        return now -| self.updated_ms > days * std.time.ms_per_day;
    }
};

pub const Stats = struct {
    active: usize = 0,
    legacy: usize = 0,
    invalid: usize = 0,
    stale: usize = 0,
    duplicates: usize = 0,
    bytes: u64 = 0,
    refreshed: usize = 0,
    cached: bool = false,
};

pub const Index = struct {
    docs: []Doc = &.{},
    stats: Stats = .{},
    now: i64 = 0,

    /// Results live in the caller's scratch arena. Only changed shards are
    /// classified and tokenized. Directory enumeration never follows symlinks.
    pub fn load(store: *mem.Store, a: Allocator, backing: Allocator, rebuild: bool) !Index {
        var dir = store.directory(false) catch |err| {
            if (err == error.FileNotFound) return .{};
            return err;
        };
        defer dir.deinit();
        const keys = try store.snapshotNames(&dir, a, true, true);
        var cached: std.StringHashMapUnmanaged(Doc) = .empty;
        if (!rebuild) cached = decode(&dir, a) catch .empty;
        const hits = readHits(&dir, a) catch HitMap.empty;
        var index: Index = .{ .docs = try a.alloc(Doc, keys.len), .now = @intCast(std.Io.Clock.real.now(dir.io).toMilliseconds()) };
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (keys, index.docs) |key, *doc| {
            const name = try std.fmt.allocPrintSentinel(a, "{s}.md", .{key}, 0);
            const stat = try dir.dir.statFile(dir.io, name, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.NotRegularFile;
            const stamp = fingerprint(stat);
            const updated: i64 = @intCast(stat.mtime.toMilliseconds());
            const previous = cached.get(key);
            if (previous != null and previous.?.stamp == stamp) {
                doc.* = previous.?;
            } else {
                doc.* = .{ .key = key, .stamp = stamp, .updated_ms = updated, .size = stat.size, .created_ms = if (previous) |old| @min(old.created_ms, updated) else updated, .kind = category(key) };
                try indexOne(&dir, a, backing, doc, name);
                index.stats.refreshed += 1;
            }
            doc.size = stat.size;
            doc.updated_ms = updated;
            doc.last_hit_ms = hits.get(doc.digest) orelse 0;
            index.stats.bytes +|= stat.size;
            switch (doc.state) {
                .legacy => index.stats.legacy += 1,
                .invalid => index.stats.invalid += 1,
                .active => {
                    index.stats.active += 1;
                    if (doc.stale(index.now)) index.stats.stale += 1;
                    if ((try seen.getOrPut(a, doc.digest)).found_existing) index.stats.duplicates += 1;
                },
            }
        }
        if (rebuild or index.stats.refreshed != 0 or cached.count() != keys.len) {
            index.stats.cached = save(&dir, a, index.docs) catch false;
        } else index.stats.cached = cached.count() > 0;
        return index;
    }
};

fn fingerprint(stat: std.Io.File.Stat) u64 {
    const values = [_]i128{ stat.inode, stat.size, stat.mtime.toNanoseconds(), stat.ctime.toNanoseconds() };
    return Hash.hash(0, std.mem.asBytes(&values));
}

pub fn digest(body: []const u8) u64 {
    return Hash.hash(0, std.mem.trim(u8, body, " \t\r\n"));
}

fn indexOne(dir: *fs.Root, a: Allocator, backing: Allocator, doc: *Doc, name: [:0]const u8) !void {
    const shard = try records.Shard.open(dir, name);
    defer shard.close();
    var scratch = std.heap.ArenaAllocator.init(backing);
    defer scratch.deinit();
    const temp = scratch.allocator();
    var meta: ?records.Metadata = null;
    const view = shard.inspect(temp, .full, &meta) catch |err| switch (err) {
        error.LegacyMemoryRecord => {
            doc.state = .legacy;
            return;
        },
        error.InvalidKnowledgeRecord => {
            doc.state = .invalid;
            return;
        },
        else => return err,
    };
    const body = switch (view) {
        .raw => |offset| try shard.body(temp, offset),
        .decoded => |content| content,
    };
    if (fingerprint(try shard.file.stat(dir.io)) != doc.stamp) return error.FileChanged;
    if (meta) |info| {
        doc.kind = std.meta.stringToEnum(Category, @tagName(info.category)).?;
        doc.created_ms = std.math.cast(i64, info.created_ms) orelse doc.updated_ms;
    }
    doc.words = try a.dupe(u64, try terms.terms(temp, body));
    doc.digest = digest(body);
}

// Cache rows contain validated slugs, timestamps, a file fingerprint and
// base64-encoded sorted term hashes. No Markdown, quotes or raw search queries.
fn save(dir: *fs.Root, a: Allocator, docs: []const Doc) !bool {
    var rows = std.Io.Writer.Allocating.init(a);
    const w = &rows.writer;
    for (docs) |doc| {
        try w.print("{s} {x} {d} {s} {s} {x} ", .{ doc.key, doc.stamp, doc.created_ms, @tagName(doc.kind), @tagName(doc.state), doc.digest });
        try std.base64.standard.Encoder.encodeWriter(w, std.mem.sliceAsBytes(doc.words));
        try w.writeByte('\n');
        if (rows.written().len > max_cache - 64) return false;
    }
    const bytes = try std.fmt.allocPrint(a, format ++ "{x}\n{s}", .{ Hash.hash(0, rows.written()), rows.written() });
    try dir.writeMode(cache_name, bytes, true, 0o600);
    return true;
}

fn decode(dir: *fs.Root, a: Allocator) !std.StringHashMapUnmanaged(Doc) {
    const file = try dir.readBinary(a, cache_name, max_cache);
    if (!std.mem.startsWith(u8, file, format)) return error.InvalidIndex;
    const end = std.mem.findScalar(u8, file, '\n') orelse return error.InvalidIndex;
    const rows = file[end + 1 ..];
    if (try std.fmt.parseInt(u64, file[format.len..end], 16) != Hash.hash(0, rows)) return error.InvalidIndex;
    var parsed: std.StringHashMapUnmanaged(Doc) = .empty;
    var lines = std.mem.tokenizeScalar(u8, rows, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const key = fields.next() orelse return error.InvalidIndex;
        try mem.validTopic(key);
        const stamp = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidIndex, 16);
        const created = try std.fmt.parseInt(i64, fields.next() orelse return error.InvalidIndex, 10);
        const kind = std.meta.stringToEnum(Category, fields.next() orelse return error.InvalidIndex) orelse return error.InvalidIndex;
        const state = std.meta.stringToEnum(State, fields.next() orelse return error.InvalidIndex) orelse return error.InvalidIndex;
        const checksum = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidIndex, 16);
        const encoded = fields.next() orelse return error.InvalidIndex;
        const len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
        if (fields.next() != null or len % 8 != 0 or len > 32768 * 8 or parsed.contains(key)) return error.InvalidIndex;
        const words = try a.alloc(u64, len / 8);
        try std.base64.standard.Decoder.decode(std.mem.sliceAsBytes(words), encoded);
        try parsed.put(a, key, .{ .key = key, .stamp = stamp, .size = 0, .created_ms = created, .updated_ms = 0, .kind = kind, .state = state, .words = words, .digest = checksum });
    }
    return parsed;
}

const HitMap = std.AutoHashMapUnmanaged(u64, i64);
fn readHits(dir: *fs.Root, a: Allocator) !HitMap {
    const bytes = try dir.readBinary(a, ".hits", 512 * 1024);
    var hits: HitMap = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const split = std.mem.findScalar(u8, line, ' ') orelse return error.InvalidHits;
        try hits.put(a, try std.fmt.parseInt(u64, line[0..split], 16), try std.fmt.parseInt(i64, line[split + 1 ..], 10));
    }
    return hits;
}

/// Best-effort access metadata only for accepted, screened recall. Updating
/// this tiny sidecar does not change topic modification times or ranking.
pub fn markHits(store: *mem.Store, a: Allocator, ids: []const u64) !void {
    if (ids.len == 0) return;
    const fd = try store.lock();
    defer fs.closeFd(fd);
    var dir = try store.directory(false);
    defer dir.deinit();
    var hits = readHits(&dir, a) catch HitMap.empty;
    const now: i64 = @intCast(std.Io.Clock.real.now(dir.io).toMilliseconds());
    if (hits.count() > 12000) hits = .empty;
    for (ids) |id| try hits.put(a, id, now);
    var out = std.Io.Writer.Allocating.init(a);
    var it = hits.iterator();
    while (it.next()) |item| try out.writer.print("{x} {d}\n", .{ item.key_ptr.*, item.value_ptr.* });
    try dir.writeMode(".hits", out.written(), true, 0o600);
}

/// Owned by a single session, used serially by its task-start hook. Only
/// term hashes, names and counters survive. No body or query is retained.
pub const Cache = struct {
    arena: ?std.heap.ArenaAllocator = null,
    index: Index = .{},
    index_stamp: u64 = 0,
    watch: ?std.c.fd_t = null,
    checked: ?std.Io.Timestamp = null,

    pub fn deinit(self: *Cache) void {
        if (self.watch) |fd| fs.closeFd(fd);
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }

    pub fn current(self: *Cache, store: *mem.Store, a: Allocator, backing: Allocator) !Index {
        var dir = store.directory(false) catch |err| {
            if (err == error.FileNotFound) {
                self.deinit();
                return .{};
            }
            return err;
        };
        defer dir.deinit();
        if (self.arena != null and try self.unchanged(store, &dir, a)) {
            var index = self.index;
            index.now = @intCast(std.Io.Clock.real.now(dir.io).toMilliseconds());
            index.stats.refreshed = 0;
            return index;
        }
        // Install before enumeration so edits concurrent with the first
        // scan are visible on the next turn. A failed watch is never fatal.
        self.deinit();
        self.watch = watchDirectory(dir.dir.handle);
        errdefer self.deinit();
        const fresh = try Index.load(store, a, backing, false);
        if (fresh.docs.len == 0 or !fresh.stats.cached) {
            self.deinit();
            return fresh;
        }
        self.checked = std.Io.Clock.awake.now(dir.io);
        self.index_stamp = fingerprint(dir.dir.statFile(dir.io, cache_name, .{ .follow_symlinks = false }) catch return fresh);
        self.arena = .init(store.root.allocator);
        const owned = self.arena.?.allocator();
        self.index = fresh;
        self.index.docs = try owned.dupe(Doc, fresh.docs);
        for (self.index.docs) |*doc| {
            doc.key = try owned.dupe(u8, doc.key);
            doc.words = try owned.dupe(u64, doc.words);
            doc.title = terms.Query.parse(doc.key);
        }
        return self.index;
    }

    fn unchanged(self: *Cache, store: *mem.Store, dir: *fs.Root, a: Allocator) !bool {
        if (fingerprint(dir.dir.statFile(dir.io, cache_name, .{ .follow_symlinks = false }) catch return false) != self.index_stamp) return false;
        if (self.watch) |fd| {
            if (changed(fd)) return false;
            // Periodic validation also covers filesystems or hard links
            // where changes can originate outside the watched directory.
            if (self.checked.?.untilNow(dir.io, .awake).toMilliseconds() < 30_000) return true;
        }
        const keys = try store.snapshotNames(dir, a, true, false);
        if (keys.len != self.index.docs.len) return false;
        // All old names still exist and the count is unchanged, so there
        // cannot be a new name. ctime also catches edits with restored mtime.
        for (self.index.docs) |doc| {
            var buf: [70]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&buf, "{s}.md", .{doc.key}, 0);
            const stat = dir.dir.statFile(dir.io, name, .{ .follow_symlinks = false }) catch return false;
            if (stat.kind != .file or fingerprint(stat) != doc.stamp) return false;
        }
        self.checked = std.Io.Clock.awake.now(dir.io);
        return true;
    }
};

// A single non-blocking watch per active project. Darwin and systems without
// /proc use the identity/size/ctime pass above on every lookup.
fn watchDirectory(directory: std.c.fd_t) ?std.c.fd_t {
    if (@import("builtin").os.tag != .linux) return null;
    const linux = std.os.linux;
    const flags = linux.IN;
    const result = linux.inotify_init1(flags.NONBLOCK | flags.CLOEXEC);
    if (linux.errno(result) != .SUCCESS) return null;
    const fd: std.c.fd_t = @intCast(result);
    var path: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/proc/self/fd/{d}", .{directory}, 0) catch unreachable;
    const mask = flags.ONLYDIR | flags.MOVE | flags.MOVE_SELF | flags.CREATE | flags.DELETE | flags.DELETE_SELF | flags.MODIFY | flags.ATTRIB | flags.CLOSE_WRITE;
    if (linux.errno(linux.inotify_add_watch(fd, name, mask)) != .SUCCESS) {
        fs.closeFd(fd);
        return null;
    }
    return fd;
}

fn changed(fd: std.c.fd_t) bool {
    if (@import("builtin").os.tag != .linux) return true;
    const Event = std.os.linux.inotify_event;
    var bytes: [8192]u8 align(@alignOf(Event)) = undefined;
    for (0..8) |_| {
        const n = std.c.read(fd, &bytes, bytes.len);
        if (n < 0) return fs.errno() != .AGAIN;
        if (n == 0) return true;
        var pos: usize = 0;
        while (pos < n) {
            const event: *const Event = @ptrCast(@alignCast(&bytes[pos]));
            // Includes loss of the watch, queue overflow and directory replacement.
            const name = event.getName() orelse return true;
            if (std.mem.endsWith(u8, name, ".md")) return true;
            pos += @sizeOf(Event) + event.len;
        }
    }
    return true;
}
