//! Explicit project memory with read compatibility for the retired extractor.
//! Never a conversation log. Linux flock on a fresh root-directory open description
//! serializes cooperating Stores across threads and processes, without creating
//! a lock file. Locks are held only for disk transactions. Caller frees
//! Entry.content.
//! 中文：项目内 memory 存储于 .thin/memory。V3 只保留当前记录；写入使用 flock + 原子替换，
//! 工具更新使用可见正文的版本校验。文件权限固定为 0600，目录为 0700。

const std = @import("std");
const fs = @import("../platform/filesystem.zig");

const records = @import("memory_record.zig");
const Root = fs.Root;
extern "c" fn fsync(c_int) c_int;
pub const directory_name = "memory";
/// The filesystem directory is the index. Titles are capped per row so one
/// entry can never make listing or retrieval unbounded.
pub const max_title_bytes: usize = records.title_bytes;
pub const default_list_limit: usize = 100;
pub const max_list_limit: usize = 1000;

/// 一次读取的结果：仅正文；没有版本字段。
pub const Entry = struct { content: []const u8 };

pub const Mutation = struct {
    action: enum { write, append, update, merge, delete },
    content: []const u8 = "",
    old_text: ?[]const u8 = null,
    expected: ?[]const u8 = null,
};

pub fn revision(content: []const u8) [32]u8 {
    var hash: [16]u8 = undefined;
    std.crypto.hash.Blake3.hash(content, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn mergeLines(a: std.mem.Allocator, original: []const u8, addition: []const u8) ![]const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, original);
    var old = std.mem.tokenizeScalar(u8, original, '\n');
    while (old.next()) |line| try seen.put(a, std.mem.trim(u8, line, " \t\r"), {});
    var lines = std.mem.tokenizeScalar(u8, addition, '\n');
    while (lines.next()) |line| {
        const key = std.mem.trim(u8, line, " \t\r");
        if (key.len == 0 or (try seen.getOrPut(a, key)).found_existing) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
        try out.appendSlice(a, line);
    }
    return out.items;
}

/// 项目 memory 的存储句柄；多个 Store 可共享同一 Root，互斥由 flock 保证。
pub const Store = struct {
    /// 项目根目录（不是 .thin/memory 本身）。
    root: *Root,
    /// Optional reference reads may decline contention; manual operations wait.
    wait_for_lock: bool = true,

    /// 创建 Store；本身不做任何磁盘操作。
    pub fn init(root: *Root) Store {
        return .{ .root = root };
    }

    /// 获取跨线程、跨进程的独占锁。每次都重新 open 根目录得到新的 open description，
    /// 使同一进程内的多个 Store 之间 flock 也能互斥。返回的 fd 需由调用方关闭。
    pub fn lock(self: *Store) !c_int {
        const fd = try fs.openDirectory(self.root.dir.handle, ".");
        errdefer fs.closeFd(fd);

        // 非阻塞尝试；EINTR 直接重试，EWOULDBLOCK 时 sleep 2ms 后再试。
        while (fs.flock(fd, fs.LOCK.EX | fs.LOCK.NB) != 0) {
            const e = fs.errno();
            if (!self.wait_for_lock and (e == .INTR or e == .AGAIN)) return error.Busy;
            if (e == .INTR) continue;
            if (e != .AGAIN) return fs.osError();
            try std.Io.sleep(self.root.io, .fromMilliseconds(2), .awake);
        }
        return fd;
    }

    /// 打开 .thin/memory 并返回新的 Root（调用方负责 deinit）。create 为 true 时才创建缺失目录；读路径从不创建路径。
    pub fn directory(self: *Store, make: bool) !Root {
        const thin = try child(self.root.dir.handle, ".thin", make);
        defer fs.closeFd(thin);

        const memory = try child(thin, directory_name, make);
        // memory 句柄由返回的 Root 持有；只有在后续失败时才由 errdefer 关闭。
        errdefer fs.closeFd(memory);
        return .{
            .dir = .{ .handle = memory },
            .io = self.root.io,
            .allocator = self.root.allocator,
            .path = try std.fs.path.join(self.root.allocator, &.{ self.root.path, ".thin", directory_name }),
        };
    }

    /// 读取 topic 正文；返回的 content 由 a 分配，调用方释放。
    fn load(_: *Store, mem: *Root, a: std.mem.Allocator, topic: []const u8, logical: bool) !Entry {
        const name = try filename(a, topic);
        defer a.free(name);
        const shard = try records.Shard.open(mem, name);
        defer shard.close();
        if (!logical) return .{ .content = try shard.body(a, try shard.rawOffset()) };
        return .{ .content = switch (try shard.view(a, .full)) {
            .raw => |offset| try shard.body(a, offset),
            .decoded => |content| content,
        } };
    }

    /// Storage bytes for compareAndReplace: historical envelopes are kept,
    /// while explicit writes round-trip exactly (without their transport tag).
    pub fn read(self: *Store, a: std.mem.Allocator, topic: []const u8) !Entry {
        return self.readEntry(a, topic, false);
    }

    /// Shared public projection for memory.read, listing and retrieval.
    pub fn readVisible(self: *Store, a: std.mem.Allocator, topic: []const u8) !Entry {
        return self.readEntry(a, topic, true) catch |err| switch (err) {
            error.LegacyMemoryRecord => error.FileNotFound,
            else => err,
        };
    }

    pub fn readReference(self: *Store, a: std.mem.Allocator, topic: []const u8) !?Entry {
        return self.readVisible(a, topic) catch |err| switch (err) {
            error.InvalidKnowledgeRecord, error.FileNotFound => null,
            else => return err,
        };
    }

    fn readEntry(self: *Store, allocator: std.mem.Allocator, topic: []const u8, logical: bool) !Entry {
        try validTopic(topic);
        const fd = try self.lock();
        defer fs.closeFd(fd);
        var mem = try self.directory(false);
        defer mem.deinit();
        return self.load(&mem, allocator, topic, logical);
    }

    /// 创建 topic；已存在返回 PathAlreadyExists。
    pub fn create(self: *Store, allocator: std.mem.Allocator, topic: []const u8, content: []const u8) !Entry {
        return self.writeContent(allocator, topic, content, .create, null);
    }

    /// 创建或整体替换；last-writer-wins，不检查旧版本。
    pub fn replace(self: *Store, allocator: std.mem.Allocator, topic: []const u8, content: []const u8) !Entry {
        return self.writeContent(allocator, topic, content, .replace, null);
    }

    /// 仅当当前正文等于 expected_content 时写入；用于自动纠错。
    pub fn compareAndReplace(self: *Store, allocator: std.mem.Allocator, topic: []const u8, expected_content: []const u8, content: []const u8) !Entry {
        return self.writeContent(allocator, topic, content, .compare, expected_content);
    }

    /// 删除 topic；不存在返回 FileNotFound。
    pub fn remove(self: *Store, topic: []const u8) !void {
        try validTopic(topic);
        const fd = try self.lock();
        defer fs.closeFd(fd);
        var mem = try self.directory(false);
        defer mem.deinit();
        try unlinkLocked(&mem, self.root.allocator, topic);
    }

    fn unlinkLocked(mem: *Root, a: std.mem.Allocator, topic: []const u8) !void {
        const name = try filename(a, topic);
        defer a.free(name);
        var parent = try mem.parent(name);
        defer parent.deinit();
        if (std.c.unlinkat(parent.fd, parent.name, 0) != 0) return fs.osError();
        if (fsync(parent.fd) != 0) return fs.osError();
    }

    const WriteMode = enum { create, replace, compare };

    fn writeContent(self: *Store, allocator: std.mem.Allocator, topic: []const u8, content: []const u8, mode: WriteMode, expected_content: ?[]const u8) !Entry {
        try validTopic(topic);
        try fs.validateText(content);
        const owned_content = try allocator.dupe(u8, content);
        errdefer allocator.free(owned_content);
        const result: Entry = .{ .content = owned_content };

        const fd = try self.lock();
        defer fs.closeFd(fd);

        var mem = try self.directory(mode != .compare);
        defer mem.deinit();

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const current = self.load(&mem, a, topic, false) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        switch (mode) {
            .create => if (current != null) return error.PathAlreadyExists,
            .compare => {
                const expected = expected_content orelse return error.InvalidArguments;
                if (current == null) return error.FileNotFound;
                if (!std.mem.eql(u8, current.?.content, expected)) return error.ContentChanged;
            },
            .replace => {},
        }

        try commit(&mem, a, topic, content, mode != .create);
        return result;
    }

    fn commit(mem: *Root, a: std.mem.Allocator, topic: []const u8, content: []const u8, overwrite: bool) !void {
        const name = try filename(a, topic);
        defer a.free(name);
        if (records.needsTag(content))
            try mem.writeTaggedText(name, records.manual_tag, content, overwrite)
        else
            try mem.writeMode(name, content, overwrite, 0o600);
        const written = fs.openAt(mem.dir.handle, name, .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (written < 0) return fs.osError();
        defer fs.closeFd(written);
        if (fsync(written) != 0 or fsync(mem.dir.handle) != 0) return fs.osError();
    }

    /// A single lock covers the read, version check, transformation and commit.
    /// The caller allocates its success response before this transaction.
    pub fn mutate(self: *Store, a: std.mem.Allocator, topic: []const u8, mutation: Mutation) !void {
        try validTopic(topic);
        const fd = try self.lock();
        defer fs.closeFd(fd);
        var dir = try self.directory(mutation.action != .delete and mutation.action != .update);
        defer dir.deinit();
        const current = self.load(&dir, a, topic, true) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (current) |entry| a.free(entry.content);
        const original = if (current) |entry| entry.content else "";
        if (mutation.expected) |expected| {
            if (current == null or !std.mem.eql(u8, expected, &revision(original))) return error.MemoryConflictReadAgain;
        } else if (current != null and (mutation.action == .write or mutation.action == .delete)) return error.ReadMemoryBeforeReplacing;
        if (mutation.action == .delete) {
            if (current == null) return error.FileNotFound;
            return unlinkLocked(&dir, a, topic);
        }
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const content = mutation.content;
        const next = switch (mutation.action) {
            .write => content,
            .append => if (original.len == 0) content else try std.mem.concat(temp, u8, &.{ original, if (original[original.len - 1] == '\n') "" else "\n", content }),
            .update => blk: {
                if (current == null) return error.FileNotFound;
                const old = mutation.old_text orelse return error.MissingMemoryText;
                if (old.len == 0) return error.MissingMemoryText;
                const start = std.mem.find(u8, original, old) orelse return error.MemoryConflictReadAgain;
                if (std.mem.find(u8, original[start + 1 ..], old) != null) return error.AmbiguousMemoryUpdate;
                break :blk try std.mem.concat(temp, u8, &.{ original[0..start], content, original[start + old.len ..] });
            },
            .merge => try mergeLines(temp, original, content),
            .delete => unreachable,
        };
        if (current != null and std.mem.eql(u8, original, next)) return;
        try fs.validateText(next);
        try commit(&dir, temp, topic, next, current != null);
    }

    pub fn coreSnapshot(self: *Store, a: std.mem.Allocator) ![]u8 {
        const entry = try self.readReference(a, "core") orelse return a.dupe(u8, "");
        return @constCast(entry.content);
    }

    pub fn topics(self: *Store, a: std.mem.Allocator) ![]const []const u8 {
        return self.topicKeys(a, false);
    }

    /// Snapshot names only; reference reads classify the opened file after unlocking.
    pub fn referenceKeys(self: *Store, a: std.mem.Allocator) ![]const []const u8 {
        return self.topicKeys(a, true);
    }

    fn topicKeys(self: *Store, a: std.mem.Allocator, for_retrieval: bool) ![]const []const u8 {
        var dir = self.directory(false) catch |err| {
            if (err == error.FileNotFound) return a.alloc([]const u8, 0);
            return err;
        };
        defer dir.deinit();
        const names = try self.snapshotNames(&dir, a, !for_retrieval, !for_retrieval);
        if (for_retrieval) return names;
        defer freeNames(a, names);
        var visible: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (visible.items) |name| a.free(name);
            visible.deinit(a);
        }
        for (names) |topic| {
            if (!try row(&dir, a, topic, null)) continue;
            try visible.ensureUnusedCapacity(a, 1);
            visible.appendAssumeCapacity(try a.dupe(u8, topic));
        }
        return visible.toOwnedSlice(a);
    }

    fn freeNames(a: std.mem.Allocator, names: []const []const u8) void {
        for (names) |name| a.free(name);
        a.free(names);
    }

    // Lock the name snapshot only. Each later projection opens one anchored
    // shard once; atomic replacements cannot mix two versions of its contents.
    pub fn snapshotNames(self: *Store, dir: *Root, a: std.mem.Allocator, include_core: bool, sorted: bool) ![]const []const u8 {
        var rows: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (rows.items) |name| a.free(name);
            rows.deinit(a);
        }
        {
            const lock_fd = try self.lock();
            defer fs.closeFd(lock_fd);
            var it = dir.dir.iterate();
            while (try it.next(dir.io)) |item| {
                if (!std.mem.endsWith(u8, item.name, ".md")) continue;
                const topic = item.name[0 .. item.name.len - 3];
                try validTopic(topic);
                if (!include_core and std.mem.eql(u8, topic, "core")) continue;
                try rows.ensureUnusedCapacity(a, 1);
                rows.appendAssumeCapacity(try a.dupe(u8, topic));
            }
        }
        if (sorted) std.mem.sort([]const u8, rows.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        return rows.toOwnedSlice(a);
    }

    pub const ListPage = struct {
        total: usize,
        offset: usize,
        count: usize,
        text: []u8,
    };

    /// Sorted page of visible topics; raw bodies are not loaded for titles.
    pub fn listPage(self: *Store, a: std.mem.Allocator, offset: usize, limit: usize) !ListPage {
        var dir = self.directory(false) catch |err| {
            if (err == error.FileNotFound) return .{ .total = 0, .offset = 0, .count = 0, .text = try a.dupe(u8, "") };
            return err;
        };
        defer dir.deinit();

        const names = try self.snapshotNames(&dir, a, false, true);
        defer freeNames(a, names);
        var total: usize = 0;
        var count: usize = 0;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        for (names) |topic| {
            const selected = total >= offset and count < limit;
            if (!try row(&dir, a, topic, if (selected) &out else null)) continue;
            total += 1;
            if (selected) count += 1;
        }
        return .{ .total = total, .offset = @min(offset, total), .count = count, .text = try out.toOwnedSlice(a) };
    }

    /// Legacy full snapshot for callers/tests that need one string. Production
    /// listing uses listPage; writes never rebuild an index.
    pub fn snapshot(self: *Store, allocator: std.mem.Allocator) ![]const u8 {
        const core = try self.coreSnapshot(allocator);
        defer allocator.free(core);
        const page = try self.listPage(allocator, 0, std.math.maxInt(usize));
        defer allocator.free(page.text);
        if (page.text.len == 0) return allocator.dupe(u8, core);
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ core, if (core.len != 0) "\n\n" else "", page.text });
    }

    fn row(mem: *Root, a: std.mem.Allocator, topic: []const u8, out: ?*std.ArrayList(u8)) !bool {
        var name_buf: [68]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}.md", .{topic}, 0);
        const shard = records.Shard.open(mem, name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer shard.close();
        const view = (if (out != null) shard.view(a, .title) else shard.view(a, .visible)) catch |err| switch (err) {
            error.LegacyMemoryRecord, error.InvalidKnowledgeRecord => return false,
            else => return err,
        };
        defer if (view == .decoded) a.free(view.decoded);
        const dst = out orelse return true;
        var buf: [max_title_bytes]u8 = undefined;
        const line = switch (view) {
            .raw => |offset| try shard.chunk(offset, &buf),
            .decoded => |text| text[0..@min(text.len, buf.len)],
        };
        var end = std.mem.findScalar(u8, line, '\n') orelse line.len;
        if (end == max_title_bytes and (view == .decoded or shard.size - view.raw > line.len)) end = completeUtf8Prefix(line);
        try fs.validateText(line[0..end]);
        try dst.print(a, "{s}.md: {s}\n", .{ topic, line[0..end] });
        return true;
    }
};

/// Return the prefix ending on a complete UTF-8 sequence. Only an incomplete
/// suffix is removed; invalid bytes elsewhere are left for validateText.
fn completeUtf8Prefix(bytes: []const u8) usize {
    var i = bytes.len;
    var continuation: usize = 0;
    while (i > 0) {
        const byte = bytes[i - 1];
        if (byte & 0xc0 == 0x80) {
            continuation += 1;
            if (continuation > 3) return bytes.len;
            i -= 1;
            continue;
        }
        const need: usize = if (byte & 0x80 == 0) 1 else if (byte & 0xe0 == 0xc0) 2 else if (byte & 0xf0 == 0xe0) 3 else if (byte & 0xf8 == 0xf0) 4 else return bytes.len;
        return if (continuation + 1 < need) i - 1 else bytes.len;
    }
    return bytes.len;
}

/// 在 parent 下打开子目录；create 为 true 且目录不存在时以 0700 创建。
fn child(parent: c_int, name: [*:0]const u8, create: bool) !c_int {
    return fs.openDirectory(parent, name) catch |err| {
        if (err != error.FileNotFound or !create) return err;
        // EEXIST：并发创建时目录已存在，视为成功。
        if (std.c.mkdirat(parent, name, 0o700) != 0 and fs.errno() != .EXIST) return fs.osError();
        if (fsync(parent) != 0) return fs.osError();
        return fs.openDirectory(parent, name);
    };
}

/// 校验 topic：1-64 字节，只允许小写字母、数字，以及非首位的 '-'，从而杜绝路径注入。
pub fn validTopic(topic: []const u8) !void {
    if (topic.len == 0 or topic.len > 64) return error.InvalidTopic;
    for (topic, 0..) |c, i| {
        if (!(c >= 'a' and c <= 'z') and !(c >= '0' and c <= '9') and !(i != 0 and c == '-')) return error.InvalidTopic;
    }
}

/// 生成 "topic.md" 形式的文件名，带 0 结尾以便传给 C 系统调用。
fn filename(a: std.mem.Allocator, topic: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}.md", .{topic}, 0);
}

// 释放 Entry 中由 a 分配的 content。

// 测试辅助：通过 realPath 取得临时目录的绝对路径，并据此创建 Root。

// 空存储的 snapshot 不产生任何副作用；两个 Store 之间 last-writer-wins。

// 并发 replace：两个 Store 都应成功，最终内容为后写者。

// 测试用 libc 声明：fork 与 waitpid 用于验证跨进程的 flock 互斥。

// 等待子进程结束。

// 子进程中使用 _exit 而非 exit，避免执行继承自父进程的退出处理。

// 验证两个线程 Store 的 replace 都被 flock 串行化，并且另一进程无法获取已持有的 flock。

// 符号链接形式的 .thin 与分片都必须被拒绝（分别返回 NotDir 与 SymlinkNotAllowed）。

// 索引只读取分片首行，不把正文加载进上下文；超出分片上限时报 ShardTooLarge。

// 排序稳定、core/分片预算独立生效，且不同项目之间互相隔离；legacy index_bytes 不限制总量。
