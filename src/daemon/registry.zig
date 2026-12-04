//! Per-UID session registry and the only live-endpoint probe used by the
//! daemon, the foreground client and the worker spawner.
//!
//! The registry is a *rebuildable* index, never a lease: an entry is written
//! atomically into the private session directory described by `~/.thin`, and
//! liveness is proven only by connecting to the endpoint and checking the
//! kernel-reported peer credentials against the worker's `hello` reply. No
//! entry is ever deleted to authorize a resume and the project resume-lock is
//! never touched here.

const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const unix = @import("unix.zig");
const protocol = @import("protocol.zig");
const cli = @import("../app/cli.zig");
const ids = @import("../app/session_id.zig");

const c = std.c;
const metadata = @import("../platform/metadata.zig");

extern "c" fn fsync(c_int) c_int;

/// Page size for the probed `list` response; not a catalog limit.
pub const max_page = 64;
/// Scan window for the probed list and unscoped id lookup. Exceeding it is reported.
pub const max_scan_entries: usize = 4096;
pub const max_project_bytes: usize = 4096;
pub const max_index_bytes: usize = 8 * 1024;
pub const max_state_bytes: usize = 32;
const index_version: u16 = 1;
const index_suffix = ".json";

/// One index entry. Borrowed for `register`; returned owned by `resolve`
/// (and by `list`) and then released with `freeRecord`/`freeRecords`.
pub const Record = struct {
    id: ids.Id,
    project: []const u8,
    /// Empty for a recognized historical locator outside this runtime. Only
    /// --continue may read one owned by a foreground launcher. Never dial it.
    endpoint: []const u8,
    owner: cli.WorkerOwner,
    owner_instance: []const u8,
    state: []const u8,
    pid: u32,
    generation: u64,
    /// Index publication time (0 for a caller-built record before registering).
    updated_ms: u64 = 0,
    /// Probe captured by list/resolve; no owned strings.
    probe: Probe = .{},
};

/// Release a record returned by `resolve`/`list`. Accepts a const pointer so a
/// caller's `const` binding does not force a mutability cast.
pub fn freeRecord(a: std.mem.Allocator, record: *const Record) void {
    a.free(@constCast(record.project));
    a.free(@constCast(record.endpoint));
    a.free(@constCast(record.owner_instance));
    a.free(@constCast(record.state));
}

pub fn freeRecords(a: std.mem.Allocator, records: []const Record) void {
    for (records) |*record| freeRecord(a, record);
    a.free(@constCast(records));
}

/// Kernel-verified `hello` identity. `peer_pid` comes from native credentials, so
/// `pid == peer_pid` proves the endpoint is served by that very process.
pub const Hello = struct {
    session: ids.Id,
    owner: cli.WorkerOwner,
    pid: u32,
    peer_pid: u32,
    peer_uid: u32,
    protocol: u16,
};

/// Live status used by the daemon `list` merge. `unknown` means the endpoint
/// answered `hello` but not `snapshot`; it is still a live owner.
pub const Probe = struct {
    live: bool = false,
    pid: u32 = 0,
    busy: bool = false,
    pending_permission: bool = false,
    attached: bool = false,
    state: State = .dead,

    pub const State = enum { dead, idle, running, waiting_approval, unknown };
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    uid: u32,
    runtime: unix.Directory,
    /// Anchored fd of `<HOME>/.thin/session-index`; never re-resolved by path.
    index_fd: c.fd_t,
    index_path: []u8,
    /// Set when a `list` scan stopped at the bounded index window. The caller
    /// must surface this; entries are still an explicit partial view, never a
    /// silently complete session total.
    list_truncated: bool = false,
    mutex: std.Io.Mutex = .init,

    /// Resolve the runtime directory and open/create the private index root.
    /// `$XDG_RUNTIME_DIR`/`HOME` come only from the supplied environment map.
    pub fn init(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Registry {
        const uid: u32 = @intCast(c.getuid());
        var runtime = try unix.Directory.resolve(a, environ, uid);
        errdefer runtime.deinit();
        return initInRuntime(a, io, environ, runtime);
    }

    /// Take ownership on success only. A connected launcher must validate
    /// live worker records against the same directory as its daemon socket.
    pub fn initInRuntime(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, runtime: unix.Directory) !Registry {
        try runtime.verify(); // Never adopt a moved directory between control discovery and /resume.
        const uid = runtime.uid;
        const home = environ.get("HOME") orelse return error.NoHomeDirectory;
        try validateAbsolutePath(home);

        const opened = try openHomeIndex(a, io, home, uid);
        return .{
            .allocator = a,
            .io = io,
            .uid = uid,
            .runtime = runtime,
            .index_fd = opened.fd,
            .index_path = opened.path,
        };
    }

    pub fn deinit(self: *Registry) void {
        fs.closeFd(self.index_fd);
        self.index_fd = -1;
        self.allocator.free(self.index_path);
        self.index_path = &.{};
        self.runtime.deinit();
        self.* = undefined;
    }

    pub fn runtimeDirectory(self: *const Registry) *const unix.Directory {
        return &self.runtime;
    }

    /// True when the most recent `list` hit the bounded scan window.
    pub fn wasTruncated(self: *const Registry) bool {
        return self.list_truncated;
    }

    /// Publish one entry. Paths in the record must already describe this
    /// registry's runtime directory; the write is a temp-file + rename so a
    /// reader never sees a partial file and a planted symlink is never followed.
    pub fn register(self: *Registry, record: Record) !void {
        if (!ids.valid(record.id)) return error.InvalidSessionID;
        try validateAbsolutePath(record.project);
        if (record.project.len > max_project_bytes) return error.InvalidInput;
        if (!std.unicode.utf8ValidateSlice(record.project)) return error.InvalidInput;
        if (!std.unicode.utf8ValidateSlice(record.endpoint)) return error.InvalidInput;
        try self.validateEndpoint(record.owner_instance, record.endpoint);
        if (record.state.len == 0 or record.state.len > max_state_bytes) return error.InvalidInput;
        for (record.state) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidInput;
        if (record.pid <= 1) return error.InvalidInput;

        const key = projectKey(record.project);

        var file_buf: [64]u8 = undefined;
        const file_name = try std.fmt.bufPrint(&file_buf, "{s}{s}", .{ record.id[0..], index_suffix });

        const bytes = try self.encode(record, key);
        defer self.allocator.free(bytes);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const key_fd = try self.openKeyDir(key, true);
        defer fs.closeFd(key_fd);
        try lockPublication(self.io, key_fd); // closing this independent fd releases the lock
        try atomicReplace(self.allocator, self.io, key_fd, file_name, bytes);
    }

    /// Find the unique entry for `id` (optionally restricted to one project).
    /// Same id under several projects is ambiguous and refused, never guessed.
    /// An unreadable or invalid entry is an error, not proof of absence.
    pub fn resolve(self: *Registry, a: std.mem.Allocator, id: ids.Id, project: ?[]const u8) !?Record {
        if (project) |proj| return self.resolveProject(a, id, proj, .normal);
        if (!ids.valid(id)) return error.InvalidSessionID;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var found: ?Record = null;
        errdefer if (found) |*record| freeRecord(a, record);
        var iter = KeyIterator.init(self);
        while (try iter.next()) |key| {
            const maybe = try self.readOne(a, id, key, null, .normal);
            var record = maybe orelse continue;
            if (found != null) {
                freeRecord(a, &record);
                return error.AmbiguousSession;
            }
            found = record;
        }
        return found;
    }

    /// Exact launcher (cwd, saved ID) only: a previous-runtime foreground
    /// publication can identify its owner type but cannot supply a live route.
    pub fn resolveForContinue(self: *Registry, a: std.mem.Allocator, id: ids.Id, project: []const u8) !?Record {
        return self.resolveProject(a, id, project, .continue_latest);
    }

    const ReadMode = enum { normal, continue_latest };

    fn resolveProject(self: *Registry, a: std.mem.Allocator, id: ids.Id, project: []const u8, mode: ReadMode) !?Record {
        if (!ids.valid(id)) return error.InvalidSessionID;
        if (project.len > max_project_bytes or !std.unicode.utf8ValidateSlice(project)) return error.InvalidInput;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.readOne(a, id, projectKey(project), project, mode);
    }

    /// Bounded, deterministic listing across every project key directory.
    /// `running_only` filters on a live endpoint probe, never on pid or index,
    /// and every returned record carries the *probe* state instead of the state
    /// text frozen into the index at registration time. The index is never
    /// rewritten here.
    pub fn list(self: *Registry, a: std.mem.Allocator, running_only: bool, page: usize) ![]Record {
        var all: std.ArrayList(Record) = .empty;
        errdefer {
            for (all.items) |*record| freeRecord(a, record);
            all.deinit(a);
        }

        try self.scan(a, &all, running_only);
        std.mem.sort(Record, all.items, {}, recordLessThan);
        const start = if (page > all.items.len / max_page) all.items.len else page * max_page;
        const end = @min(start + max_page, all.items.len);
        const result = try a.alloc(Record, end - start);
        @memcpy(result, all.items[start..end]);
        for (all.items[0..start]) |*record| freeRecord(a, record);
        for (all.items[end..]) |*record| freeRecord(a, record);
        all.deinit(a);
        return result;
    }

    /// All valid daemon-owned locators, across projects, including offline
    /// ones. No liveness probes, checkpoint reads, list window or page limit.
    /// The caller owns the result and releases it with freeRecords.
    pub fn daemonRecords(self: *Registry, a: std.mem.Allocator) ![]Record {
        var all: std.ArrayList(Record) = .empty;
        errdefer {
            for (all.items) |*record| freeRecord(a, record);
            all.deinit(a);
        }
        try self.scan(a, &all, null);
        std.mem.sort(Record, all.items, {}, recordLessThan);
        return all.toOwnedSlice(a);
    }

    /// null is the unpaged, unprobed daemon catalog; otherwise the live list.
    fn scan(self: *Registry, a: std.mem.Allocator, all: *std.ArrayList(Record), running_only: ?bool) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (running_only != null) self.list_truncated = false;
        var scanned: usize = 0;
        var keys = KeyIterator.init(self);
        keys.bounded = running_only != null;
        while (keys.next() catch |err| switch (err) {
            error.TooManySessions => {
                self.list_truncated = true;
                return;
            },
            else => return err,
        }) |key| {
            const key_fd = self.openKeyDir(key, false) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer fs.closeFd(key_fd);
            const dir: std.Io.Dir = .{ .handle = key_fd };
            var it = dir.iterate();
            while (try it.next(self.io)) |entry| {
                scanned += 1;
                if (running_only != null and scanned > max_scan_entries) {
                    self.list_truncated = true;
                    return;
                }
                if (entry.kind != .file) continue;
                if (entry.name.len != 32 + index_suffix.len) continue;
                if (!std.mem.endsWith(u8, entry.name, index_suffix)) continue;
                const id_text = entry.name[0..32];
                if (!ids.valid(id_text[0..32].*)) continue;
                const id: ids.Id = id_text[0..32].*;
                // Skip invalid publications. Don't present a partial catalog
                // as complete on a system I/O failure, cancellation or OOM.
                var record = (self.readOneLocked(a, id, key, key_fd, null, .normal) catch |err| switch (err) {
                    error.ProtocolError, error.InvalidInput, error.NotRegularFile, error.NotOwned, error.InsecurePermissions, error.UnexpectedLinkCount, error.IdentityChanged, error.SymlinkNotAllowed, error.FileTooLarge => continue,
                    error.OutOfMemory => return err,
                    else => if (running_only == null) return err else continue,
                }) orelse continue;
                // One kernel+hello verified probe decides both visibility
                // and the state the caller displays; it never starts a
                // Runtime and never takes the controller role.
                errdefer freeRecord(a, &record);
                if (running_only) |filter| {
                    record.probe = self.probeUnlocked(record, probe_timeout_ms);
                    if (!probeVisible(record.probe.state, filter)) {
                        freeRecord(a, &record);
                        continue;
                    }
                    const state = try a.dupe(u8, stateLabel(record.probe.state));
                    a.free(record.state);
                    record.state = state;
                } else if (record.owner != .daemon) {
                    freeRecord(a, &record);
                    continue;
                }
                try all.append(a, record);
            }
        }
    }

    /// Retire only the publication belonging to a joined worker. The per-key
    /// lock serializes compare+unlink with register in other processes.
    pub fn unpublish(self: *Registry, id: ids.Id, project: []const u8, expected_endpoint: []const u8) !void {
        if (!ids.valid(id)) return error.InvalidSessionID;
        try validateAbsolutePath(project);
        if (expected_endpoint.len == 0) return error.InvalidInput;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const key = projectKey(project);
        const key_fd = self.openKeyDir(key, false) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer fs.closeFd(key_fd);
        try lockPublication(self.io, key_fd);
        const record = (try self.readOneLocked(self.allocator, id, key, key_fd, project, .normal)) orelse return;
        defer freeRecord(self.allocator, &record);
        if (!std.mem.eql(u8, record.endpoint, expected_endpoint)) return;
        if (record.owner == .daemon and !try self.checkpointAbsent(project, id)) return;
        var buf: [64]u8 = undefined;
        const name_z = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ id[0..], index_suffix }, 0);
        if (c.unlinkat(key_fd, name_z, 0) != 0) {
            if (fs.errno() == .NOENT) return;
            return fs.osError();
        }
    }

    /// Do not erase history on an unavailable project, unreadable checkpoint
    /// or damaged archive marker. Only an absent checkpoint is disposable.
    fn checkpointAbsent(self: *Registry, project: []const u8, id: ids.Id) !bool {
        var root = try fs.Root.open(self.allocator, self.io, project);
        defer root.deinit();
        // Check the actual entry, not a higher-level reader that might also
        // return FileNotFound for a missing .gitignore in a populated archive.
        const thin = fs.openDirectory(root.dir.handle, ".thin") catch |err| switch (err) {
            error.FileNotFound => return true,
            else => return err,
        };
        defer fs.closeFd(thin);
        const sessions = fs.openDirectory(thin, "sessions") catch |err| switch (err) {
            error.FileNotFound => return true,
            else => return err,
        };
        defer fs.closeFd(sessions);
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, "{s}.session", .{id}, 0);
        const dir: std.Io.Dir = .{ .handle = sessions };
        _ = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return true,
            else => return err,
        };
        return false;
    }

    /// True only when the endpoint is served by the exact live worker described
    /// by the record. A live pid or an index entry alone is never enough.
    pub fn isLive(self: *Registry, record: Record, timeout_ms: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.isLiveUnlocked(record, timeout_ms);
    }

    fn isLiveUnlocked(self: *Registry, record: Record, timeout_ms: u32) bool {
        if (!self.endpointMatches(record.owner_instance, record.endpoint)) return false;
        const greeting = self.client().hello(record.endpoint, timeout_ms) catch return false;
        if (!std.mem.eql(u8, &greeting.session, &record.id)) return false;
        if (greeting.owner != record.owner) return false;
        if (greeting.protocol != protocol.version) return false;
        // The kernel pid of the socket peer must be the pid the worker claims;
        // a recycled pid or a different process at the path cannot pass this.
        if (greeting.pid != greeting.peer_pid) return false;
        if (greeting.pid != record.pid) return false;
        return true;
    }

    /// `hello` + optional `snapshot` for list/attach display. Never starts a
    /// Runtime and never takes the controller role.
    pub fn probe(self: *Registry, record: Record, timeout_ms: u32) Probe {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.probeUnlocked(record, timeout_ms);
    }

    fn probeUnlocked(self: *Registry, record: Record, timeout_ms: u32) Probe {
        var result: Probe = .{};
        if (!self.endpointMatches(record.owner_instance, record.endpoint)) return result;

        var conn = unix.connect(self.allocator, record.endpoint, self.uid, .{
            .io = self.io,
            .timeout_ms = timeout_ms,
        }) catch return result;
        defer conn.close();

        const greeting = self.client().exchangeHello(&conn, timeout_ms) catch return result;
        if (!std.mem.eql(u8, &greeting.session, &record.id) or greeting.owner != record.owner) return result;
        if (greeting.protocol != protocol.version or greeting.pid != greeting.peer_pid) return result;
        if (greeting.pid != record.pid) return result;
        result.live = true;
        result.pid = greeting.pid;
        result.state = .unknown;

        var reply = self.client().exchange(&conn, 2, "snapshot", timeout_ms) catch return result;
        defer reply.deinit();
        const object = switch (reply.value) {
            .object => |object| object,
            else => return result,
        };
        // `protocol.encodeSnapshot` publishes every probe field inside the
        // nested `snapshot` object, so a usable reply stays `unknown` here.
        applySnapshotProbe(&result, object);
        return result;
    }

    fn endpointMatches(self: *const Registry, owner_instance: []const u8, endpoint: []const u8) bool {
        if (!validOwnerInstance(owner_instance)) return false;
        if (endpoint.len > unix.max_socket_path_len) return false;
        var expected_buf: [unix.max_socket_path_len + 1]u8 = undefined;
        const expected = std.fmt.bufPrint(&expected_buf, "{s}/workers/{s}.sock", .{
            self.runtime.path, owner_instance,
        }) catch return false;
        return std.mem.eql(u8, expected, endpoint);
    }

    /// Recognize the two runtime layouts used by Directory.resolve, but never
    /// expose, dial or stat an old path (its directories are not verified now).
    fn historicalEndpoint(self: *const Registry, instance: []const u8, endpoint: []const u8) bool {
        if (endpoint.len > unix.max_socket_path_len) return false;
        validateAbsolutePath(endpoint) catch return false;
        var buf: [unix.max_socket_path_len + 1]u8 = undefined;
        const suffix = std.fmt.bufPrint(&buf, "/workers/{s}.sock", .{instance}) catch return false;
        if (!std.mem.endsWith(u8, endpoint, suffix)) return false;
        const root = endpoint[0 .. endpoint.len - suffix.len];
        if (std.mem.endsWith(u8, root, "/thin")) {
            // Old publishers appended "/thin" to XDG_RUNTIME_DIR verbatim.
            // Allow redundant separators only at that join, never for dialing.
            const base = std.mem.trimEnd(u8, root[0 .. root.len - "/thin".len], "/");
            return std.mem.indexOf(u8, base, "//") == null and std.mem.indexOf(u8, root, "/./") == null;
        }
        const fallback = std.fmt.bufPrint(&buf, "/tmp/thin-{d}", .{self.uid}) catch return false;
        return std.mem.eql(u8, root, fallback) or (std.mem.startsWith(u8, root, "/private/") and std.mem.eql(u8, root["/private".len..], fallback));
    }

    fn validateEndpoint(self: *const Registry, owner_instance: []const u8, endpoint: []const u8) !void {
        if (!validOwnerInstance(owner_instance)) return error.InvalidInput;
        if (!self.endpointMatches(owner_instance, endpoint)) return error.InvalidInput;
    }

    // -- encoding --------------------------------------------------------- --

    fn encode(self: *Registry, record: Record, key: [32]u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const w = &out.writer;
        try w.print("{{\"v\":{d},\"id\":", .{index_version});
        try writeString(w, record.id[0..]);
        try w.writeAll(",\"project\":");
        try writeString(w, record.project);
        try w.writeAll(",\"project_key\":");
        try writeString(w, &key);
        try w.writeAll(",\"owner\":");
        try writeString(w, @tagName(record.owner));
        try w.writeAll(",\"owner_instance\":");
        try writeString(w, record.owner_instance);
        try w.writeAll(",\"endpoint\":");
        try writeString(w, record.endpoint);
        try w.writeAll(",\"state\":");
        try writeString(w, record.state);
        const now_ms: u64 = @intCast(@max(0, std.Io.Clock.real.now(self.io).toMilliseconds()));
        const updated = if (record.updated_ms == 0) now_ms else record.updated_ms;
        try w.print(",\"updated_ms\":{d},\"generation\":{d},\"pid\":{d}}}", .{
            updated, record.generation, record.pid,
        });
        if (out.written().len > max_index_bytes) return error.InvalidInput;
        return self.allocator.dupe(u8, out.written());
    }

    // -- reading --------------------------------------------------------- --

    fn readOne(self: *Registry, a: std.mem.Allocator, id: ids.Id, key: [32]u8, project: ?[]const u8, mode: ReadMode) !?Record {
        const key_fd = self.openKeyDir(key, false) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer fs.closeFd(key_fd);
        return self.readOneLocked(a, id, key, key_fd, project, mode);
    }

    fn readOneLocked(self: *Registry, a: std.mem.Allocator, id: ids.Id, key: [32]u8, key_fd: c.fd_t, project: ?[]const u8, mode: ReadMode) !?Record {
        var name_buf: [64]u8 = undefined;
        const name_z = try std.fmt.bufPrintSentinel(&name_buf, "{s}{s}", .{ id[0..], index_suffix }, 0);
        const fd = fs.openAt(key_fd, name_z, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (fd < 0) return if (fs.errno() == .NOENT) null else fs.osError();
        defer fs.closeFd(fd);

        const st = try metadata.statFd(fd);
        if (st.mode & c.S.IFMT != c.S.IFREG) return error.NotRegularFile;
        if (st.uid != self.uid) return error.NotOwned;
        if (st.mode & 0o777 != 0o600) return error.InsecurePermissions;
        if (st.nlink != 1) return error.UnexpectedLinkCount;
        if (!try fs.sameObjectAt(fd, key_fd, name_z)) return error.IdentityChanged;
        // Read one byte past the limit, so a larger file cannot be accepted
        // merely because its first max_index_bytes form a complete JSON value.
        var buffer: [max_index_bytes + 1]u8 = undefined;
        const n = try fs.fileFromFd(fd).readPositionalAll(self.io, &buffer, 0);
        if (n > max_index_bytes) return error.FileTooLarge;
        if (n == 0) return error.ProtocolError;

        return try self.decode(a, buffer[0..n], id, key, project, mode);
    }

    fn decode(self: *Registry, a: std.mem.Allocator, bytes: []const u8, id: ids.Id, key: [32]u8, project: ?[]const u8, mode: ReadMode) !Record {
        const doc = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProtocolError,
        };
        defer doc.deinit();
        const object = switch (doc.value) {
            .object => |object| object,
            else => return error.ProtocolError,
        };

        const version_value = object.get("v") orelse return error.ProtocolError;
        if (jsonU64(version_value) != index_version) return error.ProtocolError;

        const id_text = jsonString(object.get("id")) orelse return error.ProtocolError;
        if (id_text.len != 32 or !std.mem.eql(u8, id_text, id[0..])) return error.ProtocolError;

        const project_text = jsonString(object.get("project")) orelse return error.ProtocolError;
        try validateAbsolutePath(project_text);
        if (project_text.len > max_project_bytes or !std.unicode.utf8ValidateSlice(project_text)) return error.ProtocolError;
        if (project) |expected| if (!std.mem.eql(u8, expected, project_text)) return error.ProtocolError;

        const key_text = jsonString(object.get("project_key")) orelse return error.ProtocolError;
        if (!std.mem.eql(u8, key_text, &key) or !std.mem.eql(u8, &projectKey(project_text), &key)) return error.ProtocolError;

        const owner_text = jsonString(object.get("owner")) orelse return error.ProtocolError;
        const owner = std.meta.stringToEnum(cli.WorkerOwner, owner_text) orelse return error.ProtocolError;

        const instance = jsonString(object.get("owner_instance")) orelse return error.ProtocolError;
        if (!validOwnerInstance(instance)) return error.ProtocolError;

        const endpoint = jsonString(object.get("endpoint")) orelse return error.ProtocolError;
        if (!std.unicode.utf8ValidateSlice(endpoint)) return error.ProtocolError;
        const current_endpoint = self.endpointMatches(instance, endpoint);
        if (!current_endpoint) {
            if (owner == .foreground and mode != .continue_latest) return error.ProtocolError;
            if (!self.historicalEndpoint(instance, endpoint)) return error.ProtocolError;
        }

        const state = jsonString(object.get("state")) orelse return error.ProtocolError;
        if (state.len == 0 or state.len > max_state_bytes) return error.ProtocolError;
        for (state) |byte| if (byte < 0x21 or byte > 0x7e) return error.ProtocolError;

        const pid_value = jsonU64(object.get("pid") orelse return error.ProtocolError);
        if (pid_value <= 1 or pid_value > std.math.maxInt(u32)) return error.ProtocolError;
        const generation = jsonU64(object.get("generation") orelse return error.ProtocolError);
        const updated_ms = jsonU64(object.get("updated_ms") orelse return error.ProtocolError);

        const owned_project = try a.dupe(u8, project_text);
        errdefer a.free(owned_project);
        const owned_endpoint = try a.dupe(u8, if (current_endpoint) endpoint else "");
        errdefer a.free(owned_endpoint);
        const owned_instance = try a.dupe(u8, instance);
        errdefer a.free(owned_instance);
        const owned_state = try a.dupe(u8, state);
        return .{
            .id = id,
            .project = owned_project,
            .endpoint = owned_endpoint,
            .owner = owner,
            .owner_instance = owned_instance,
            .state = owned_state,
            .pid = @intCast(pid_value),
            .generation = generation,
            .updated_ms = updated_ms,
        };
    }

    // -- endpoint probing ------------------------------------------------- --

    fn client(self: *Registry) EndpointClient {
        return .init(self.allocator, self.io, self.uid);
    }

    // -- index directories ------------------------------------------------- --

    fn openKeyDir(self: *Registry, key: [32]u8, create: bool) !c.fd_t {
        var buf: [33]u8 = undefined;
        @memcpy(buf[0..32], &key);
        buf[32] = 0;
        if (create) return ensurePrivateDir(self.allocator, self.index_fd, buf[0..32], self.uid);
        return openPrivateDir(self.index_fd, buf[0..32 :0], self.uid, false);
    }

    const KeyIterator = struct {
        registry: *Registry,
        it: std.Io.Dir.Iterator,
        scanned: usize = 0,
        bounded: bool = true,

        fn init(registry: *Registry) KeyIterator {
            const dir: std.Io.Dir = .{ .handle = registry.index_fd };
            return .{ .registry = registry, .it = dir.iterate() };
        }

        fn next(self: *KeyIterator) !?([32]u8) {
            while (true) {
                const entry = (try self.it.next(self.registry.io)) orelse return null;
                self.scanned += 1;
                if (self.bounded and self.scanned > max_scan_entries) return error.TooManySessions;
                if (entry.kind != .directory) continue;
                if (entry.name.len != 32 or !ids.valid(entry.name[0..32].*)) continue;
                return entry.name[0..32].*;
            }
        }
    };
};

/// Default per-probe budget for registry-driven liveness checks.
pub const probe_timeout_ms: u32 = 200;

fn recordLessThan(_: void, left: Record, right: Record) bool {
    const order = std.mem.order(u8, left.project, right.project);
    if (order != .eq) return order == .lt;
    return std.mem.order(u8, left.id[0..], right.id[0..]) == .lt;
}

pub fn projectKey(project: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(project, &digest, .{});
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

fn validOwnerInstance(instance: []const u8) bool {
    if (instance.len == 0 or instance.len > 32) return false;
    for (instance) |byte| {
        if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return false;
    }
    return true;
}

fn validateAbsolutePath(path: []const u8) !void {
    if (path.len == 0 or path.len > max_project_bytes) return error.InvalidInput;
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidInput;
    if (!std.fs.path.isAbsolute(path)) return error.InvalidInput;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidInput;
}

const OpenedIndex = struct { fd: c.fd_t, path: []u8 };

/// Walk HOME without following symlinks, then create/verify the private
/// `session-index` root. Ordinary HOME may be 0755; only these subdirectories
/// are required to be 0700. Metadata paths are not UNIX socket paths, so the
/// 107-byte AF_UNIX limit does not apply here.
fn openHomeIndex(a: std.mem.Allocator, io: std.Io, home: []const u8, uid: u32) !OpenedIndex {
    // Preserve HOME's no-dot/no-traversal policy, allowing only known Darwin
    // /tmp and /var aliases in the shared component-wise nofollow walker.
    var parts = std.mem.tokenizeScalar(u8, home, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
    const fd = try metadata.openDirectoryPath(a, home);
    defer fs.closeFd(fd);
    const thin_fd = try ensurePrivateDir(a, fd, ".thin", uid);
    defer fs.closeFd(thin_fd);
    const index_fd = try ensurePrivateDir(a, thin_fd, "session-index", uid);
    errdefer fs.closeFd(index_fd);

    const dir: std.Io.Dir = .{ .handle = index_fd };
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buffer);
    return .{ .fd = index_fd, .path = try a.dupe(u8, buffer[0..n]) };
}

/// Create-if-missing plus verify: real directory, owned by `uid`, exactly 0700.
/// An owned permissive mode is tightened; a foreign owner or symlink is refused.
fn ensurePrivateDir(a: std.mem.Allocator, parent: c.fd_t, name: []const u8, uid: u32) !c.fd_t {
    if (name.len == 0 or name.len > 255) return error.InvalidInput;
    if (std.mem.findScalar(u8, name, 0) != null or std.mem.findScalar(u8, name, '/') != null) return error.InvalidInput;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidInput;
    const z = try a.dupeSentinel(u8, name, 0);
    defer a.free(z);

    if (c.mkdirat(parent, z.ptr, 0o700) != 0) {
        const errno = fs.errno();
        if (errno != .EXIST) return fs.osError();
    }
    return openPrivateDir(parent, z.ptr, uid, true);
}

fn openPrivateDir(parent: c.fd_t, name: [*:0]const u8, uid: u32, repair_mode: bool) !c.fd_t {
    const fd = try fs.openDirectory(parent, name);
    errdefer fs.closeFd(fd);
    var st = try metadata.statFd(fd);
    if (st.mode & c.S.IFMT != c.S.IFDIR) return error.NotDirectory;
    if (st.uid != uid) return error.NotOwned;
    if (!try fs.sameObjectAt(fd, parent, name)) return error.IdentityChanged;
    if (st.mode & 0o777 != 0o700) {
        if (!repair_mode) return error.InsecurePermissions;
        if (c.fchmod(fd, 0o700) != 0) return fs.osError();
        st = try metadata.statFd(fd);
        if (st.mode & 0o777 != 0o700) return error.InsecurePermissions;
    }
    if (!try fs.sameObjectAt(fd, parent, name)) return error.IdentityChanged;
    return fd;
}

fn unlinkIfSame(fd: c.fd_t, parent: c.fd_t, name: [*:0]const u8) void {
    if (fs.sameObjectAt(fd, parent, name) catch false) _ = c.unlinkat(parent, name, 0);
}

fn atomicReplace(a: std.mem.Allocator, io: std.Io, dir: c.fd_t, name: []const u8, bytes: []const u8) !void {
    var name_buf: [80]u8 = undefined;
    const name_z = try std.fmt.bufPrintSentinel(&name_buf, "{s}", .{name}, 0);
    var temp_buf: [80]u8 = undefined;
    var temp: [:0]u8 = undefined;
    var fd: c.fd_t = -1;
    for (0..16) |_| {
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        temp = try std.fmt.bufPrintSentinel(&temp_buf, ".tmp-{s}", .{std.fmt.bytesToHex(random, .lower)}, 0);
        fd = fs.openAt(
            dir,
            temp,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
            0o600,
        );
        if (fd >= 0) break;
        if (fs.errno() != .EXIST) return fs.osError();
    }
    if (fd < 0) return error.TempNameExhausted;
    defer fs.closeFd(fd);
    defer unlinkIfSame(fd, dir, temp);

    try fs.fileFromFd(fd).writePositionalAll(io, bytes, 0);
    if (c.fchmod(fd, 0o600) != 0) return fs.osError();
    const st = try metadata.statFd(fd);
    if (st.mode & c.S.IFMT != c.S.IFREG or st.uid != @as(u32, @intCast(c.getuid())) or
        st.nlink != 1 or st.mode & 0o777 != 0o600) return error.InsecurePermissions;
    try fsyncFd(fd);
    if (!try fs.sameObjectAt(fd, dir, temp)) return error.IdentityChanged;
    if (c.renameat(
        dir,
        temp,
        dir,
        name_z,
    ) != 0) return fs.osError();
    try fsyncFd(dir);
    _ = a;
}

fn lockPublication(io: std.Io, dir_fd: c.fd_t) !void {
    // Same bounded directory flock as other per-project stores. Contention or
    // cancellation leaves the file intact; no lockfile needs recovery.
    for (0..100) |_| {
        if (fs.flock(dir_fd, fs.LOCK.EX | fs.LOCK.NB) == 0) return;
        const errno = fs.errno();
        if (errno != .AGAIN and errno != .INTR) return fs.osError();
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.RegistryBusy;
}

fn fsyncFd(fd: c.fd_t) !void {
    while (true) {
        if (fsync(fd) == 0) return;
        if (fs.errno() == .INTR) continue; // EINTR
        return fs.osError();
    }
}

fn jsonU64(value: std.json.Value) u64 {
    return switch (value) {
        .integer => |int| if (int >= 0) @intCast(int) else 0,
        else => 0,
    };
}

/// One pending approval is present only when the snapshot carries a non-null
/// approval id. This is the only field that may produce `waiting_approval`.
fn pendingApproval(value: ?std.json.Value) bool {
    return switch (value orelse return false) {
        .null => false,
        .integer => |id| id != 0,
        .float => |id| id != 0,
        .string => |text| text.len != 0 and !std.mem.eql(u8, text, "null"),
        else => false,
    };
}

/// Probe fields of one `snapshot` reply, read from the nested object the wire
/// actually sends.
const SnapshotProbe = struct {
    busy: bool,
    pending_permission: bool,
    attached: bool,
    state: Probe.State,
};

/// Read the nested `"snapshot": {...}` object of one snapshot reply. `null`
/// means the reply carried no usable snapshot (missing or wrong-typed object,
/// or a `busy` flag that is not a bool), so the caller must keep `unknown`
/// rather than reporting a live owner as idle/running by default.
fn readSnapshotProbe(object: std.json.ObjectMap) ?SnapshotProbe {
    const nested = switch (object.get("snapshot") orelse return null) {
        .object => |value| value,
        else => return null,
    };
    const busy = jsonBool(nested.get("busy")) orelse return null;
    // The wire publishes the pending approval id as `pending` (null when no
    // approval is waiting); a missing/`null` id is never "waiting".
    const pending = pendingApproval(nested.get("pending"));
    return .{
        .busy = busy,
        .pending_permission = pending,
        .attached = jsonBool(nested.get("attached")) orelse false,
        .state = probeState(busy, pending),
    };
}

/// Apply one snapshot reply to an already `hello`-verified probe. Without a
/// usable nested snapshot the probe keeps the `unknown` state set after
/// `hello`; nothing is ever inferred from the index or from a default.
fn applySnapshotProbe(result: *Probe, object: std.json.ObjectMap) void {
    const snapshot = readSnapshotProbe(object) orelse return;
    result.busy = snapshot.busy;
    result.pending_permission = snapshot.pending_permission;
    result.attached = snapshot.attached;
    result.state = snapshot.state;
}

/// Probe state from the two independent owner flags: a waiting approval wins
/// over a busy task because it is the condition a reattached viewer must see and
/// answer.
pub fn probeState(busy: bool, pending_permission: bool) Probe.State {
    if (pending_permission) return .waiting_approval;
    if (busy) return .running;
    return .idle;
}

/// State text returned for one probed record. `dead` is reported as
/// `unreachable`, the word the daemon `list` reply already uses, and a live
/// owner whose snapshot timed out stays `unknown` rather than being guessed as
/// running or idle.
pub fn stateLabel(state: Probe.State) []const u8 {
    return switch (state) {
        .dead => "unreachable",
        .idle => "idle",
        .running => "running",
        .waiting_approval => "waiting_approval",
        .unknown => "unknown",
    };
}

/// `running_only` keeps exactly the records with real work in flight: a busy
/// snapshot or a pending approval. A live owner whose snapshot timed out is
/// still listed as `unknown` (never as running); idle and dead records are
/// dropped.
pub fn probeVisible(state: Probe.State, running_only: bool) bool {
    if (!running_only) return true;
    return switch (state) {
        .running, .waiting_approval, .unknown => true,
        .idle, .dead => false,
    };
}

fn jsonBool(value: ?std.json.Value) ?bool {
    return switch (value orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn writeString(w: *std.Io.Writer, text: []const u8) !void {
    try std.json.Stringify.encodeJsonString(text, .{}, w);
}

/// Minimal read-only `hello`/`snapshot` client for one endpoint. It never
/// attaches, never takes an epoch and never submits anything.
const EndpointClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    uid: u32,

    fn init(a: std.mem.Allocator, io: std.Io, uid: u32) EndpointClient {
        return .{ .allocator = a, .io = io, .uid = uid };
    }

    fn hello(self: EndpointClient, endpoint: []const u8, timeout_ms: u32) !Hello {
        var conn = unix.connect(self.allocator, endpoint, self.uid, .{
            .io = self.io,
            .timeout_ms = timeout_ms,
        }) catch return error.Unavailable;
        defer conn.close();
        return self.exchangeHello(&conn, timeout_ms);
    }

    fn exchangeHello(self: EndpointClient, conn: *unix.Connection, timeout_ms: u32) !Hello {
        var doc = try self.exchange(conn, 1, "hello", timeout_ms);
        defer doc.deinit();
        const object = switch (doc.value) {
            .object => |object| object,
            else => return error.ProtocolError,
        };
        const session_text = jsonString(object.get("session")) orelse return error.ProtocolError;
        if (session_text.len != 32) return error.ProtocolError;
        const session: ids.Id = session_text[0..32].*;
        if (!ids.valid(session)) return error.ProtocolError;

        const owner_text = jsonString(object.get("owner")) orelse return error.ProtocolError;
        const owner = std.meta.stringToEnum(cli.WorkerOwner, owner_text) orelse return error.ProtocolError;

        const pid_value = jsonU64(object.get("pid") orelse return error.ProtocolError);
        if (pid_value <= 1 or pid_value > std.math.maxInt(u32)) return error.ProtocolError;
        const proto_value = jsonU64(object.get("protocol") orelse return error.ProtocolError);
        if (proto_value != protocol.version) return error.ProtocolError;
        if (pid_value != conn.peer.pid or conn.peer.pid == 0) return error.PeerPidMismatch;
        if (conn.peer.uid != self.uid) return error.PeerUidMismatch;

        return .{
            .session = session,
            .owner = owner,
            .pid = @intCast(pid_value),
            .peer_pid = @intCast(conn.peer.pid),
            .peer_uid = conn.peer.uid,
            .protocol = @intCast(proto_value),
        };
    }

    const Reply = struct {
        value: std.json.Value,
        doc: std.json.Parsed(std.json.Value),
        fn deinit(self: *Reply) void {
            self.doc.deinit();
            self.* = undefined;
        }
    };

    fn exchange(self: EndpointClient, conn: *unix.Connection, request_id: u64, op: []const u8, timeout_ms: u32) !Reply {
        var req_buf: [160]u8 = undefined;
        const request = if (std.mem.eql(u8, op, "hello"))
            try std.fmt.bufPrint(&req_buf, "{{\"v\":{d},\"id\":{d},\"op\":\"hello\",\"view\":\"viewer\"}}", .{ protocol.version, request_id })
        else
            try std.fmt.bufPrint(&req_buf, "{{\"v\":{d},\"id\":{d},\"op\":\"{s}\"}}", .{ protocol.version, request_id, op });

        const wait: unix.Wait = .{ .io = self.io, .timeout_ms = timeout_ms };
        try conn.writeFrame(request, wait);
        return self.readReply(conn, request_id, wait);
    }

    fn readReply(self: EndpointClient, conn: *unix.Connection, request_id: u64, wait: unix.Wait) !Reply {
        const frame = (try conn.readFrame(wait)) orelse return error.ConnectionClosed;
        defer self.allocator.free(frame);
        if (!std.unicode.utf8ValidateSlice(frame)) return error.ProtocolError;

        const doc = std.json.parseFromSlice(std.json.Value, self.allocator, frame, .{ .allocate = .alloc_always }) catch return error.ProtocolError;
        errdefer doc.deinit();
        const object = switch (doc.value) {
            .object => |object| object,
            else => return error.ProtocolError,
        };
        if (jsonU64(object.get("v") orelse return error.ProtocolError) != protocol.version) return error.ProtocolError;
        if (jsonU64(object.get("id") orelse return error.ProtocolError) != request_id) return error.ProtocolError;
        const ok = jsonBool(object.get("ok")) orelse return error.ProtocolError;
        if (!ok) return error.Unavailable;
        return .{ .value = doc.value, .doc = doc };
    }
};

pub const ManagedSummary = struct {
    state: protocol.ManagedState = .unknown,
    title: @import("../core/session_metadata.zig").Title = .{},
};

/// Caller supplies the endpoint and hello-verified PID captured when *its*
/// worker was started, never an index row. Verify the peer before sending a
/// single owner-only projection request. No hello/pump, attach or full view.
/// At most 3 x 12ms socket waits per worker, including a silent peer. A fixed
/// scratch budget covers framing and parsing even for an incompatible reply.
pub fn managedSummary(io: std.Io, uid: u32, endpoint: []const u8, pid: u32, id: ids.Id) !ManagedSummary {
    var scratch: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fixed.allocator();
    const wait: unix.Wait = .{ .io = io, .timeout_ms = 12 };
    var conn = try unix.connect(a, endpoint, uid, wait);
    defer conn.close();
    return exchangeManaged(&conn, wait, pid, id);
}

fn exchangeManaged(conn: *unix.Connection, wait: unix.Wait, pid: u32, id: ids.Id) !ManagedSummary {
    if (pid <= 1 or conn.peer.pid != pid) return error.PeerPidMismatch;
    const request = std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"op\":\"snapshot\",\"managed_summary\":true}}", .{protocol.version});
    try conn.writeFrame(request, wait);
    var reply = try EndpointClient.init(conn.allocator, wait.io, conn.peer.uid).readReply(conn, 1, wait);
    defer reply.deinit();
    const object = reply.value.object;
    const session = jsonString(object.get("session")) orelse return error.ProtocolError;
    if (!std.mem.eql(u8, session, &id)) return error.ProtocolError;
    const state = jsonString(object.get("state")) orelse return error.ProtocolError;
    const title = jsonString(object.get("title")) orelse return error.ProtocolError;
    const result: ManagedSummary = .{
        .state = std.meta.stringToEnum(protocol.ManagedState, state) orelse return error.ProtocolError,
        .title = .fromText(title),
    };
    if (!std.mem.eql(u8, result.title.text(), title)) return error.ProtocolError;
    return result;
}

/// Public readiness probe used by the worker spawner.
pub fn helloEndpoint(a: std.mem.Allocator, io: std.Io, uid: u32, endpoint: []const u8, timeout_ms: u32) !Hello {
    return EndpointClient.init(a, io, uid).hello(endpoint, timeout_ms);
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

// One whole reply frame parsed the way `EndpointClient.exchange` consumes it:
// the envelope (`v`, `id`, `ok`) must be exact, not merely present.

// Apply one whole snapshot reply to a probe that `hello` already confirmed
// live, exactly as `probeUnlocked` does.
