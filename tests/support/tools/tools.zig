const TempProject = @import("../tests/temp_project.zig");
fn schemasFor(image_on: bool, background_on: bool) []const p.ToolSchema {
    return schemasWith(image_on, background_on, true, false);
}

fn schemasForServices(enabled: bool) []const p.ToolSchema {
    return schemasFor(enabled, false);
}

// All inputs are local fixtures. The child sees only filenames, so its command
// (echoed on batch rows) cannot accidentally supply the missing middle bytes.
const ForegroundOutputFixture = struct {
    tmp: std.testing.TmpDir,
    root: fs.Root,
    env: std.process.Environ.Map,
    store: OutputStore = .{},
    arena: std.heap.ArenaAllocator,
    credential: []const u8 = secret,
    revision: std.atomic.Value(u64) = .init(0),
    const secret = "fixture-only-credential";
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fake", .context_tokens = 65536 } };

    fn init() !@This() {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const n = try tmp.dir.realPath(std.testing.io, &path);
        return .{ .tmp = tmp, .root = try fs.Root.open(std.testing.allocator, std.testing.io, path[0..n]), .env = std.process.Environ.Map.init(std.testing.allocator), .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    }
    fn deinit(self: *@This()) void {
        self.store.deinit();
        self.arena.deinit();
        self.env.deinit();
        self.root.deinit();
        self.tmp.cleanup();
    }
    fn contains(raw: *anyopaque, bytes: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return std.mem.indexOf(u8, bytes, self.credential) != null;
    }
    fn bind(self: *@This()) Tools {
        return .{ .root = &self.root, .environment = &self.env, .config = &config, .memory = undefined, .allow_memory = false, .output_store = &self.store, .diagnostic_path_guard = .{ .context = self, .contains_fn = contains, .revision = &self.revision } };
    }
    fn streamFile(self: *@This(), path: []const u8, size: usize, fill: u8, offset: usize, marker: []const u8) !void {
        const data = try self.arena.allocator().alloc(u8, size);
        @memset(data, fill);
        @memcpy(data[offset..][0..marker.len], marker);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }
    fn call(self: *@This(), tools: *Tools, name: []const u8, args: anytype) !Execution {
        const ex = tools.executor();
        ex.begin_batch_fn.?(ex.context);
        // Each call has its own lifetime, as when a later turn reads a result.
        var call_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer call_arena.deinit();
        const a = call_arena.allocator();
        const prepared = try ex.prepare_fn(ex.context, a, .{ .id = "fixture-call", .name = name, .arguments = try std.json.Stringify.valueAlloc(a, args, .{}) });
        var cancel: p.Cancellation = .{};
        const result = try ex.execute_fn(ex.context, a, prepared, &cancel);
        return .{ .text = try self.arena.allocator().dupe(u8, result.text), .is_error = result.is_error, .truncated = result.truncated };
    }
    fn json(self: *@This(), result: Execution) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), result.text, .{});
    }
    fn integer(object: std.json.Value, key: []const u8, expected: usize) !void {
        try std.testing.expectEqual(@as(i64, @intCast(expected)), (object.object.get(key) orelse return error.MissingOutputField).integer);
    }
    fn reference(row: std.json.Value, out: usize, err: usize) ![]const u8 {
        try integer(row, "stdout_bytes", out);
        try integer(row, "stderr_bytes", err);
        try std.testing.expect(row.object.get("truncated").?.bool);
        const ref = row.object.get("output_ref") orelse return error.MissingOutputRef;
        // These modest fixtures fit in the retention store, not the preview.
        try integer(ref, "stdout_bytes", out);
        try integer(ref, "stderr_bytes", err);
        const id = ref.object.get("id").?.string;
        try std.testing.expectEqual(@as(usize, 32), id.len);
        for (id) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
        return id;
    }
    fn page(self: *@This(), tools: *Tools, id: []const u8, stream: []const u8, offset: usize, limit: usize, stored: usize, expected: []const u8) !void {
        const result = try self.call(tools, "read_file", .{ .output_id = id, .stream = stream, .offset = offset, .limit = limit });
        try std.testing.expect(!result.is_error);
        const value = try self.json(result);
        try std.testing.expectEqualStrings(bash_output_encoding, value.object.get("output_encoding").?.string);
        try integer(value, "stored_bytes", stored);
        try integer(value, "offset", offset);
        try integer(value, "next_offset", offset + limit); // interior page; raw bytes, not escaped length
        try std.testing.expectEqualStrings(expected, value.object.get("content").?.string);
    }
};

const FakeBackground = struct {
    calls: usize = 0,
    checks: usize = 0,
    controls: usize = 0,
    poisoned: bool = false,
    cleanup_failed: bool = false,
    last_command: []const u8 = "",
    last_title: ?[]const u8 = null,
    last_startup_ms: u32 = 0,
    last_grace_ms: u32 = 0,
    last_cleanup_ms: u32 = 0,
    last_query: background.Query = .{ .action = .list },
    start_text: []const u8 = "{\"id\":\"0123456789ab-1\",\"status\":\"running\"}",
    control_text: []const u8 = "{\"id\":\"0123456789ab-1\",\"status\":\"exited\",\"exit_code\":0}",

    fn service(self: *@This()) background.Service {
        return .{ .context = self, .start_fn = @This().start, .control_fn = @This().control, .check_fn = @This().check };
    }

    fn check(raw: *anyopaque) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.checks += 1;
        if (self.poisoned) return error.CleanupFailed;
    }

    fn start(raw: *anyopaque, a: std.mem.Allocator, s: background.Start, cancel: *const p.Cancellation) anyerror!background.Result {
        _ = a;
        _ = cancel;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_command = s.command;
        self.last_title = s.title;
        self.last_startup_ms = s.startup_timeout_ms;
        self.last_grace_ms = s.term_grace_ms;
        self.last_cleanup_ms = s.cleanup_timeout_ms;
        return .{ .text = self.start_text, .cleanup_failed = self.cleanup_failed };
    }

    fn control(raw: *anyopaque, a: std.mem.Allocator, q: background.Query, cancel: *const p.Cancellation) anyerror!background.Result {
        _ = a;
        _ = cancel;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.controls += 1;
        self.last_query = q;
        return .{ .text = self.control_text };
    }
};
