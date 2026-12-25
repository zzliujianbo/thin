test "Codex listing uses explicit route, visibility and advertised efforts" {
    var listing = try parseListing(std.testing.allocator,
        \\{"models":[{"slug":"sample/raw","visibility":"list","supported_in_api":false,"context_window":12345,"max_context_window":99999,"supported_reasoning_levels":[{"effort":"high","description":""},{"effort":"ultra","description":""}]},{"slug":"hidden","visibility":"hide"}]}
    , .openai_codex);
    defer listing.deinit(std.testing.allocator);
    const row = listing.directory.rows[listing.directory.find(.openai_codex, "sample/raw").?];
    try std.testing.expectEqual(Protocol.responses, row.protocol);
    try std.testing.expectEqual(@as(?u32, 12345), row.tokens);
    try std.testing.expect(row.available == true);
    try std.testing.expectEqualStrings("high", row.reasoning.?.declaration().map.high.?);
    try std.testing.expect(row.reasoning.?.declaration().map.off == null);
    try std.testing.expect(listing.directory.rows[listing.directory.find(.openai_codex, "hidden").?].available == false);
    var empty = try parseListing(std.testing.allocator, "{\"models\":[]}", .openai_codex);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(bit(.openai_codex), empty.directory_mask);
}
test "metadata lexical validation permits deep JSON and respects quoted escapes" {
    const a = std.testing.allocator;
    var buffer: [2048]u8 = undefined;
    for ([_]usize{ 31, 32 }) |levels| {
        var w = std.Io.Writer.fixed(&buffer);
        try w.writeAll("{\"data\":[],\"unknown\":");
        for (0..levels) |_| try w.writeByte('[');
        try w.writeAll("null");
        for (0..levels) |_| try w.writeByte(']');
        try w.writeByte('}');
        var listing = try parseListing(a, buffer[0..w.end], .deepseek);
        listing.deinit(a);
    }
    const quoted =
        \\{"data":[],"extra":{"text":"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[\\\"{}","next":true}}
    ;
    var quoted_listing = try parseListing(a, quoted, .deepseek);
    defer quoted_listing.deinit(a);
    try std.testing.expectError(error.DuplicateField, parseListing(a, "{\"data\":[],\"extra\":{\"x\":1,\"x\":2}}", .deepseek));
    try std.testing.expectError(error.DuplicateField, parseCache(a, "{\"version\":1,\"version\":1,\"attempted\":0,\"records\":[]}"));
    try std.testing.expectError(error.UnexpectedEndOfInput, boundJson(a, "{\"x\":\"unterminated"));
    try std.testing.expectError(error.SyntaxError, boundJson(a, "{]"));
    const many = try a.alloc(u8, 2 * 32768 + 1);
    defer a.free(many);
    many[0] = '[';
    for (0..32768) |i| {
        many[1 + 2 * i] = '0';
        many[2 + 2 * i] = if (i == 32767) ']' else ',';
    }
    many[many.len - 3] = ']';
    try boundJson(a, many[0 .. many.len - 2]);
    many[many.len - 3] = ',';
    try std.testing.expectError(error.UnexpectedEndOfInput, boundJson(a, many[0 .. many.len - 2]));
}
test "metadata malformed and duplicate caches remain untouched" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"version\":1,\"version\":1,\"attempted\":0,\"records\":[]}", .err = error.DuplicateField },
        .{ .body = "{\"version\":", .err = error.UnexpectedEndOfInput },
    };
    for (cases) |case| {
        try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = file_name, .data = case.body });
        const before = try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{});
        try std.testing.expectError(case.err, claim(&sandbox.root, all_mask, true));
        try std.testing.expectError(case.err, commit(&sandbox.root, all_mask, .{}));
        try std.testing.expectEqual(before.inode, (try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{})).inode);
        const result = try sandbox.root.read(std.testing.allocator, file_name, 0, case.body.len + 1);
        defer std.testing.allocator.free(result.data);
        try std.testing.expectEqualStrings(case.body, result.data);
    }
}
test "metadata callers select explicit or scheme proxy without moving credentials" {
    const Probe = struct {
        url: []const u8 = "",
        route: enum { explicit, environment, direct } = .direct,
        auth: ?[]const u8 = null,
        codex: bool = false,

        fn inspect(raw: *anyopaque, client: *const curl.Client, url: []const u8, headers: []const std.http.Header) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings(self.url, url);
            switch (self.route) {
                .direct => try std.testing.expect(client.route.proxy_url == null and client.route.no_proxy == null),
                .explicit => {
                    try std.testing.expectEqualStrings("http://127.0.0.1:8081", client.route.proxy_url orelse return error.MissingProxy);
                    try std.testing.expect(client.route.no_proxy == null);
                },
                .environment => {
                    try std.testing.expectEqualStrings("http://127.0.0.1:8082", client.route.proxy_url orelse return error.WrongScheme);
                    try std.testing.expectEqualStrings("*", client.route.no_proxy.?);
                },
            }
            // Exact set (also excludes credentials on OpenCode and models.dev).
            try std.testing.expectEqual(@as(usize, 3) + @intFromBool(self.auth != null) + @as(usize, if (self.codex) 2 else 0), headers.len);
            try header(headers, "User-Agent", "ThinAgent-metadata-check/1.0");
            try header(headers, "Accept-Encoding", "identity");
            try header(headers, "Accept", "application/json");
            if (self.auth) |value| try header(headers, "Authorization", value);
            if (self.codex) {
                try header(headers, "chatgpt-account-id", "sample-account");
                try header(headers, "originator", "thin");
            }
        }
        fn header(headers: []const std.http.Header, name: []const u8, value: []const u8) !void {
            for (headers) |h| if (std.ascii.eqlIgnoreCase(name, h.name)) return std.testing.expectEqualStrings(value, h.value);
            return error.MissingHeader;
        }
    };
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://127.0.0.1:8083");
    try env.put("HTTPS_PROXY", "http://127.0.0.1:8082");
    try env.put("NO_PROXY", "*");
    const cancel: p.Cancellation = .{};
    var probe: Probe = .{};
    var req: Request = .{ .io = std.testing.io, .env = &env, .timeout_ms = 5000, .cancel = &cancel, .test_wire = .{ .context = &probe, .get = Probe.inspect } };
    for ([_]@TypeOf(probe.route){ .explicit, .environment, .direct }) |mode| {
        probe.route = mode;
        if (mode == .direct) try env.put("HTTPS_PROXY", ""); // HTTP_PROXY alone cannot route an HTTPS listing.
        req.explicit_url = if (mode == .explicit) "http://127.0.0.1:8081" else null;
        for (providers.Id.all) |id| {
            probe.codex = id == .openai_codex;
            probe.url = switch (id) {
                .deepseek => "https://api.deepseek.com/models",
                .openai => "https://api.openai.com/v1/models",
                .openrouter => "https://openrouter.ai/api/v1/models",
                .bailian => "https://dashscope.aliyuncs.com/compatible-mode/v1/models",
                .opencode_go => "https://opencode.ai/inference/go/v1/models",
                .opencode_zen => "https://opencode.ai/inference/v1/models",
                .openai_codex => "https://chatgpt.com/backend-api/codex/models?client_version=" ++ @import("version.zig").number,
            };
            probe.auth = switch (id) {
                .deepseek, .openai, .bailian => "Bearer sample-key",
                .openai_codex => "Bearer sample-token",
                else => null,
            };
            if (probe.codex) {
                var token = "sample-token".*;
                var account = "sample-account".*;
                const credential: codex_auth.RequestCredential = .{ .access_token = &token, .account_id = &account };
                try std.testing.expectError(error.TestWireIntercepted, fetchCodexListing(a, req, &credential));
            } else try std.testing.expectError(error.TestWireIntercepted, fetch(a, req, id, "sample-key"));
        }
        probe.url = "https://llm-abc.cn-beijing.maas.aliyuncs.com/api/v1/models?page_no=1&page_size=100";
        probe.auth = "Bearer sample-key";
        probe.codex = false;
        req.workspace = try providers.BailianWorkspace.parse("llm-abc");
        try std.testing.expectError(error.TestWireIntercepted, fetch(a, req, .bailian, "sample-key"));
        req.workspace = .{};
        probe.url = "https://models.dev/api.json";
        probe.auth = null;
        probe.codex = false;
        try std.testing.expectError(error.TestWireIntercepted, fetchDev(a, req));
    }
}

test "Codex private fetch seam uses exact headers and fixed production scope" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/models?client_version=" ++ @import("version.zig").number, codex_listing_url);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/models?client_version={s}", .{ server.socket.address.getPort(), @import("version.zig").number });
    defer a.free(url);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var cancel: p.Cancellation = .{};
    var req: Request = .{ .io = io, .env = &env, .timeout_ms = 5000, .cancel = &cancel };
    var token = [_]u8{ 'f', 'a', 'k', 'e', '-', 't', 'o', 'k', 'e', 'n' };
    var account = [_]u8{ 'f', 'a', 'k', 'e', '-', 'a', 'c', 'c', 'o', 'u', 'n', 't' };
    const credential: codex_auth.RequestCredential = .{ .access_token = &token, .account_id = &account };
    var tls = try MetadataTls.init(&env);
    defer tls.tmp.cleanup();
    var server_job = try tls.serve(server, "/models?client_version=" ++ @import("version.zig").number, .codex, "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{\"models\":[]}");
    defer server_job.kill(io);
    var listing = try fetchCodexAt(a, req, &credential, url);
    defer listing.deinit(a);
    try std.testing.expect((try server_job.wait(io)).success());
    try std.testing.expectEqual(bit(.openai_codex), listing.directory_mask);
    try std.testing.expectEqualStrings("fake-token", &token);
    req.timeout_ms = 0;
    try std.testing.expectError(error.RequestTimeout, fetchCodexAt(a, req, &credential, url));
    cancel.cancel();
    try std.testing.expectError(error.Canceled, fetchCodexAt(a, req, &credential, url));
}
test "metadata loopback transport success redirects size short body and cleanup" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const cancel: p.Cancellation = .{};
    const req: Request = .{ .io = io, .env = &env, .timeout_ms = 5000, .cancel = &cancel };
    var tls = try MetadataTls.init(&env);
    defer tls.tmp.cleanup();
    const close_head = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n";
    const streamed_oversized = try a.alloc(u8, close_head.len + 512 * 1024 + 1);
    defer a.free(streamed_oversized);
    @memcpy(streamed_oversized[0..close_head.len], close_head);
    @memset(streamed_oversized[close_head.len..], ' ');
    const cases = [_]struct { response: []const u8, err: ?anyerror }{
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}", .err = null },
        .{ .response = "HTTP/1.1 302 Found\r\nLocation: /not-followed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .err = error.MetadataHttpStatus },
        // No body callback is possible. Waiting for body data would report
        // IncompleteMetadata instead of rejecting the 503 at its head.
        .{ .response = "HTTP/1.1 503 Unavailable\r\nContent-Length: 100\r\nConnection: close\r\n\r\n", .err = error.MetadataHttpStatus },
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{}", .err = error.IncompleteMetadata },
        .{ .response = streamed_oversized, .err = null },
    };
    for (cases) |case| {
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        const url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/models", .{server.socket.address.getPort()});
        defer a.free(url);
        var worker = try tls.serve(server, "/models", if (case.err == null) .public else .key, case.response);
        defer worker.kill(io);
        if (case.err) |err| {
            try std.testing.expectError(err, fetchUrl(a, req, url, "synthetic-test-key"));
        } else {
            const body = try fetchUrl(a, req, url, null);
            defer a.free(body);
            if (case.response.ptr != streamed_oversized.ptr) {
                var parsed = try parseListing(a, body, .deepseek);
                defer parsed.deinit(a);
            } else try std.testing.expectEqual(@as(usize, 512 * 1024 + 1), body.len);
        }
        try std.testing.expect((try worker.wait(io)).success());
    }
}
test "metadata uses only context_window and exact provider raw names" {
    const a = std.testing.allocator;
    const body =
        \\{"object":"list","data":[{"id":"deepseek-flash","context_window":12345,"max_tokens":2},{"id":"deepseek-v4-pro","max_tokens":8192,"input_tokens":100000,"output_tokens":3}]}
    ;
    var values = try parseListing(a, body, .deepseek);
    defer values.deinit(a);
    try std.testing.expectEqual(@as(?u32, 12345), testRow(&values, .deepseek, "deepseek-flash").tokens);
    try std.testing.expect(testRow(&values, .deepseek, "deepseek-v4-pro").tokens == null);
    var other = try parseListing(a, body, .opencode_go);
    defer other.deinit(a);
    try std.testing.expect(other.directory.find(.deepseek, "deepseek-flash") == null);
    var absent = try parseListing(a, "{\"data\":[{\"id\":\"deepseek-flash\",\"context_window\":null}]}", .deepseek);
    defer absent.deinit(a);
    try std.testing.expect(testRow(&absent, .deepseek, "deepseek-flash").tokens == null);
    const shared = "{\"data\":[{\"id\":\"minimax-m2.7\",\"context_window\":204800}]}";
    var zen = try parseListing(a, shared, .opencode_zen);
    defer zen.deinit(a);
    try std.testing.expectEqual(@as(?u32, 204800), testRow(&zen, .opencode_zen, "minimax-m2.7").tokens);
    try std.testing.expect(zen.directory.find(.opencode_go, "minimax-m2.7") == null);
}
test "metadata rejects invalid IDs capacities duplicate IDs and shapes" {
    const bad = [_][]const u8{
        "[]",                                                      "{}",                                                 "{\"data\":{}}",                                          "{\"data\":[{}]}",
        "{\"data\":[{\"id\":\"\"}]}",                              "{\"data\":[{\"id\":\"x\"},{\"id\":\"x\"}]}",         "{\"data\":[{\"id\":\"x\",\"context_window\":0}]}",       "{\"data\":[{\"id\":\"x\",\"context_window\":-1}]}",
        "{\"data\":[{\"id\":\"x\",\"context_window\":16777217}]}", "{\"data\":[{\"id\":\"x\",\"context_window\":1.5}]}", "{\"data\":[{\"id\":\"x\",\"context_window\":\"100\"}]}",
    };
    for (bad) |body| try std.testing.expectError(error.InvalidMetadata, parseListing(std.testing.allocator, body, .deepseek));
    try std.testing.expectError(error.DuplicateField, parseListing(std.testing.allocator, "{\"data\":[],\"data\":[]}", .deepseek));
}
test "metadata accepts listings and IDs beyond old capacity limits" {
    const a = std.testing.allocator;
    var buffer: [32768]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("{\"data\":[");
    for (0..513) |i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("{{\"id\":\"model-{d}\"}}", .{i});
    }
    try writer.writeAll("]}");
    var large_list = try parseListing(a, buffer[0..writer.end], .deepseek);
    defer large_list.deinit(a);
    try std.testing.expectEqual(@as(usize, 513), large_list.directory.count);
    writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("{\"data\":[{\"id\":\"");
    for (0..257) |_| try writer.writeByte('a');
    try writer.writeAll("\"}]}");
    var long_id = try parseListing(a, buffer[0..writer.end], .deepseek);
    defer long_id.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), long_id.directory.count);
}
test "metadata private roundtrip claims once and merges only successful providers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var first = try testRoot(tmp.dir);
    defer first.deinit();
    var second = try testRoot(tmp.dir);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try load(&first)).directory.count);
    try std.testing.expectEqual(@as(u8, 0), (try claim(&first, 0, false)).mask);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, file_name, .{}));
    try std.testing.expectEqual(all_mask, (try claim(&first, all_mask, false)).mask);
    try std.testing.expectEqual(@as(u8, 0), (try claim(&second, all_mask, false)).mask);
    try std.testing.expectEqual(bit(.deepseek), (try claim(&second, bit(.deepseek), true)).mask);
    var original: Listing = .{};
    defer original.deinit(std.testing.allocator);
    for (providers.Id.all) |id| {
        var source = try testOfficialListing(std.testing.allocator, id, "raw/id", 1000, "raw/id");
        defer source.deinit(std.testing.allocator);
        try mergeOfficial(std.testing.allocator, &original, &source, id);
    }
    var initial = try commit(&first, all_mask, original);
    defer initial.deinit(std.testing.allocator);
    var refreshed = try parseListing(std.testing.allocator, "{\"data\":[{\"id\":\"deepseek-flash\",\"context_window\":2000,\"effort\":{\"supported_levels\":[\"low\",\"high\",\"max\"]}}]}", .deepseek);
    defer refreshed.deinit(std.testing.allocator);
    var cache = try commit(&second, bit(.deepseek), refreshed);
    defer cache.deinit(std.testing.allocator);
    const row = cache.directory.rows[cache.directory.find(.deepseek, "deepseek-flash").?];
    try std.testing.expectEqual(@as(?u32, 2000), row.tokens);
    try std.testing.expectEqualStrings("max", row.reasoning.?.declaration().map.max.?);
    try std.testing.expectEqual(@as(?u32, 1000), cache.directory.rows[cache.directory.find(.opencode_zen, "raw/id").?].tokens);
    var loaded = try load(&first);
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(cache.directory.count, loaded.directory.count);
    try std.testing.expectEqual(cache.directory_mask, loaded.directory_mask);
    const stat = try tmp.dir.statFile(std.testing.io, file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    var unchanged = try commit(&first, 0, .{});
    defer unchanged.deinit(std.testing.allocator);
    try std.testing.expectEqual(stat.inode, (try tmp.dir.statFile(std.testing.io, file_name, .{})).inode);
}
test "metadata rejects old future unknown and malformed cache without writing" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const a = std.testing.allocator;
    for (0..cache_version + 2) |version| {
        if (version >= 16 and version <= cache_version) continue;
        const body = try std.fmt.allocPrint(a, "{{\"version\":{d},\"models\":[]}}", .{version});
        defer a.free(body);
        try sandbox.root.writeMode(file_name, body, true, 0o600);
        const before = try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{});
        if (version < @as(usize, cache_version)) {
            // Older schemas are classified for claims, never migrated here.
            try std.testing.expectError(error.OutdatedMetadataCache, load(&sandbox.root));
            try std.testing.expectError(error.OutdatedMetadataCache, commitAt(&sandbox.root, all_mask, .{}, 1000));
        } else {
            try std.testing.expectError(error.InvalidMetadata, load(&sandbox.root));
            try std.testing.expectError(error.InvalidMetadata, claimAt(&sandbox.root, all_mask | dev_bit, true, 1000, .{}));
            try std.testing.expectError(error.InvalidMetadata, commitAt(&sandbox.root, all_mask, .{}, 1000));
        }
        const bytes = try sandbox.root.read(a, file_name, 0, body.len + 1);
        defer a.free(bytes.data);
        try std.testing.expectEqualStrings(body, bytes.data);
        try std.testing.expectEqual(before.inode, (try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{})).inode);
    }
    for ([_][]const u8{
        "{\"version\":16,\"dev_input_price_threshold\":123}",
        "{\"version\":16,\"models\":[{\"provider\":\"deepseek\",\"id\":\"raw/id\",\"dev_input_price_flat_limit\":null,\"unknown\":1}]}",
        "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"raw/id\",\"dev_input_price_threshold\":null}]}",
        "{\"version\":17,\"attempted\":0}",
        "{\"version\":17,\"records\":[]}",
        "{\"version\":17,\"unknown\":false}",
        "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"raw/id\",\"unknown\":1}]}",
        "{\"version\":17,\"refresh\":[{\"unknown\":0},{},{},{},{}]}",
    }) |body| {
        try sandbox.root.writeMode(file_name, body, true, 0o600);
        const before = try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{});
        try std.testing.expectError(error.UnknownField, claimAt(&sandbox.root, all_mask, true, 1000, .{}));
        try std.testing.expectEqual(before.inode, (try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{})).inode);
        const bytes = try sandbox.root.read(a, file_name, 0, body.len + 1);
        defer a.free(bytes.data);
        try std.testing.expectEqualStrings(body, bytes.data);
    }
}
test "version 16 cache keeps offline capabilities and refresh state until the next save" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const a = std.testing.allocator;
    const body =
        \\{"version":16,"directory_mask":1,"models":[
        \\  {"provider":"deepseek","id":"raw/id","available":true,"protocol":"chat","context_window":65536,
        \\   "reasoning":{"format":"deepseek","map":{"off":"off","high":"high"}},"dev_protocol":"chat","dev_output_tokens":8192,
        \\   "dev_input_price_threshold":4096,"dev_input_price_flat_limit":null}],
        \\ "refresh":[{"generation":7,"last_attempt_ms":10,"last_success_ms":11,"successful":true},{},{},{},{"generation":23}]}
    ;
    try sandbox.root.writeMode(file_name, body, true, 0o600);
    var cache = try load(&sandbox.root);
    defer cache.deinit(a);
    const entry = dynamicEntry(&cache, .deepseek, "raw/id").?;
    try std.testing.expectEqual(@as(?u32, 65536), contextFor(&cache, entry));
    try std.testing.expectEqual(@as(?u32, 8192), outputFor(&cache, entry));
    try std.testing.expectEqualStrings("high", cache.directory.rows[0].reasoning.?.declaration().map.high.?);
    try std.testing.expectEqual(Refresh{ .generation = 7, .last_attempt_ms = 10, .last_success_ms = 11, .successful = true }, cache.refresh[0]);
    const original = try sandbox.root.read(a, file_name, 0, body.len + 1);
    defer a.free(original.data);
    try std.testing.expectEqualStrings(body, original.data);

    var claimed = try claimAt(&sandbox.root, dev_bit, true, 100, .{});
    defer claimed.cache.deinit(a);
    const saved = try sandbox.root.read(a, file_name, 0, 4096);
    defer a.free(saved.data);
    try std.testing.expect(std.mem.find(u8, saved.data, std.fmt.comptimePrint("\"version\":{d}", .{cache_version})) != null);
    try std.testing.expect(std.mem.find(u8, saved.data, "dev_input_price_") == null);
    var reloaded = try load(&sandbox.root);
    defer reloaded.deinit(a);
    try std.testing.expectEqual(cache.refresh[0], reloaded.refresh[0]);
    try std.testing.expectEqual(@as(u64, 24), reloaded.refresh[providers.Id.all.len].generation);
    try std.testing.expectEqual(@as(?u32, 8192), outputFor(&reloaded, dynamicEntry(&reloaded, .deepseek, "raw/id").?));
}
test "cache version separates OpenAI and public directory claim slots" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidMetadata, parseCache(a, "{\"version\":17,\"directory_mask\":16}"));
    try std.testing.expectError(error.InvalidMetadata, parseCache(a, "{\"version\":18,\"refresh\":[{},{},{},{},{}]}"));
    var cache = try parseCache(a,
        \\{"version":18,"directory_mask":16,"refresh":[{},{},{},{},{"generation":7},{"generation":11}]}
    );
    defer cache.deinit(a);
    try std.testing.expect(hasDirectory(&cache, .openai));
    try std.testing.expectEqual(@as(u64, 7), cache.refresh[@backingInt(providers.Id.openai)].generation);
    try std.testing.expectEqual(@as(u64, 11), cache.refresh[providers.Id.all.len].generation);
}

test "version 19 migrates OpenRouter and models.dev claims by source without losing Codex membership" {
    const a = std.testing.allocator;
    const router = bit(.openrouter);
    const dev = providers.Id.all.len;
    const codex_hex = "123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0";
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const body = "{\"version\":19,\"directory_mask\":24,\"codex_source\":\"" ++ codex_hex ++ "\",\"models\":[{\"provider\":\"openai_codex\",\"id\":\"prior\",\"available\":true,\"protocol\":\"responses\",\"context_window\":8192}],\"refresh\":[{\"generation\":1},{\"generation\":2},{\"generation\":3},{\"generation\":4},{\"generation\":5},{\"generation\":27,\"last_attempt_ms\":1000,\"last_success_ms\":1001,\"successful\":true}]}";
    try sandbox.root.writeMode(file_name, body, true, 0o600);
    var old = try load(&sandbox.root);
    defer old.deinit(a);
    try std.testing.expect(hasDirectory(&old, .openai) and hasDirectory(&old, .openai_codex) and !hasDirectory(&old, .openrouter));
    try std.testing.expectEqualStrings(codex_hex, &old.codex_source.?);
    try std.testing.expectEqualStrings("prior", dynamicEntry(&old, .openai_codex, "prior").?.model.name);
    for (0..5) |i| try std.testing.expectEqual(@as(u64, i + 1), old.refresh[i].generation);
    try std.testing.expectEqual(Refresh{}, old.refresh[@backingInt(providers.Id.openrouter)]);
    try std.testing.expectEqual(@as(u64, 27), old.refresh[dev].generation);
    var claimed = try claimAt(&sandbox.root, router | dev_bit, false, 1002, .{});
    defer claimed.cache.deinit(a);
    try std.testing.expectEqual(router, claimed.mask);
    try std.testing.expectEqual(@as(u64, 1), claimed.generations[@backingInt(providers.Id.openrouter)]);
    var listing = try testOfficialListing(a, .openrouter, "org/model", 12000, "");
    defer listing.deinit(a);
    var published = try commitClaimedAt(&sandbox.root, router, listing, claimed.generations, 1010);
    defer published.cache.deinit(a);
    try std.testing.expectEqual(router, published.accepted);
    var upgraded = try load(&sandbox.root);
    defer upgraded.deinit(a);
    try std.testing.expectEqualSlices(Refresh, old.refresh[0..5], upgraded.refresh[0..5]);
    try std.testing.expectEqual(old.refresh[dev], upgraded.refresh[dev]);
    try std.testing.expectEqualStrings(codex_hex, &upgraded.codex_source.?);
    try std.testing.expectEqual(@as(u32, 12000), dynamicEntry(&upgraded, .openrouter, "org/model").?.model.context_tokens);
    try std.testing.expectEqual(@as(u8, 0), eligible(&upgraded, router | dev_bit, 1011, .{}));
    for ([_][]const u8{
        "{\"version\":19,\"directory_mask\":32}",
        "{\"version\":19,\"models\":[{\"provider\":\"openrouter\",\"id\":\"unexpected\"}]}",
        "{\"version\":19,\"refresh\":[{},{},{},{},{},{},{}]}",
        "{\"version\":20,\"refresh\":[{},{},{},{},{},{}]}",
    }) |invalid| try std.testing.expectError(error.InvalidMetadata, parseCache(a, invalid));
}

test "Bailian occupies a new refresh slot without inheriting models.dev from v20" {
    const t = std.testing;
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    try sandbox.root.writeMode(file_name,
        \\{"version":20,"directory_mask":32,"models":[{"provider":"openrouter","id":"org/model","available":true,"protocol":"chat","context_window":50000}],
        \\ "refresh":[{},{},{},{},{},{"generation":17},{"generation":31,"last_attempt_ms":1000,"last_success_ms":1001,"successful":true}]}
    , true, 0o600);
    const service = bit(.bailian);
    var claimed = try claimAt(&sandbox.root, service | dev_bit, false, 1002, .{});
    defer claimed.cache.deinit(t.allocator);
    try t.expectEqual(service, claimed.mask);
    try t.expectEqual(@as(u64, 1), claimed.generations[@backingInt(providers.Id.bailian)]);
    var listing = try parseListing(t.allocator,
        \\{"object":"list","data":[{"id":"qwen-plus","protocol":"responses","context_window":1,"effort":{"supported_levels":["high"]}},
        \\ {"id":"qwen3-coder-flash"},{"id":"qwen-unverified"},{"id":"text-embedding-v4"},{"id":"gpt-4o"}]}
    , .bailian);
    defer listing.deinit(t.allocator);
    try t.expectEqual(@as(usize, 5), listing.directory.count);
    var published = try commitClaimedAt(&sandbox.root, service, listing, claimed.generations, 1003);
    defer published.cache.deinit(t.allocator);
    try t.expectEqual(service, published.accepted);
    var cache = try load(&sandbox.root);
    defer cache.deinit(t.allocator);
    try t.expectEqual(@as(u64, 31), cache.refresh[providers.Id.all.len].generation);
    try t.expectEqual(@as(u64, 17), cache.refresh[@backingInt(providers.Id.openrouter)].generation);
    try t.expect(findEntry(&cache, "openrouter/org/model") != null);
    try t.expect(findEntry(&cache, "bailian/qwen-max") == null);
    const entry = findEntry(&cache, "bailian/qwen-plus").?;
    try t.expectEqual(Protocol.chat, entry.model.protocol);
    try t.expectEqual(@as(u32, 1000000), entry.model.context_tokens);
    try t.expect(capacityFor(&cache, entry) == null);
    try t.expectEqualStrings("4096", entryDeclaration(&cache, entry).?.map.low.?);
    try t.expect(findEntry(&cache, "bailian/qwen-unverified").?.model.protocol == .auto);
    try t.expect(findEntry(&cache, "bailian/text-embedding-v4").?.model.protocol == .auto);
    try t.expectError(error.InvalidMetadata, parseCache(t.allocator, "{\"version\":20,\"directory_mask\":64}"));
    try t.expectError(error.InvalidMetadata, parseCache(t.allocator, "{\"version\":20,\"models\":[{\"provider\":\"bailian\",\"id\":\"qwen-plus\"}]}"));
}

test "version 16 cache validates retired fields and retained capabilities" {
    const prefix = "{\"version\":16,\"models\":[{\"provider\":\"deepseek\",\"id\":\"raw/id\",";
    inline for (.{ "\"dev_input_price_threshold\":\"4096\"", "\"dev_input_price_flat_limit\":0", "\"dev_input_price_threshold\":4096,\"context_window\":\"8192\"" }) |fields| {
        try std.testing.expectError(error.InvalidMetadata, parseCache(std.testing.allocator, prefix ++ fields ++ "}]}"));
    }
    try std.testing.expectError(error.DuplicateField, parseCache(std.testing.allocator, prefix ++ "\"dev_input_price_threshold\":null,\"dev_input_price_threshold\":4096}]}"));
}
test "version 15 ambiguous public profiles are outdated rather than migrated" {
    try std.testing.expectError(error.OutdatedMetadataCache, parseCache(std.testing.allocator,
        \\{"version":15,"models":[{"provider":"opencode_go","id":"raw/id","dev_protocol":"anthropic","dev_present":true,"dev_reasoning":{"format":"anthropic","map":{"high":"high"}}}]}
    ));
}
test "metadata stale document is rebuilt by manual and automatic claims only" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const a = std.testing.allocator;
    // A claim against a missing cache still starts at generation 1.
    var first = try claimAt(&sandbox.root, all_mask, true, 900, .{});
    defer first.cache.deinit(a);
    try std.testing.expectEqual(@as(u64, 1), first.generations[0]);
    const stale = "{\"version\":12,\"attempted\":1750000000000,\"records\":[{\"id\":\"legacy\",\"context_window\":4096}],\"models\":[{\"provider\":\"deepseek\",\"id\":\"legacy\",\"context_window\":4096}]}";
    var listing: Listing = .{};
    defer listing.deinit(a);
    for (providers.Id.all) |id| {
        var source = try testOfficialListing(a, id, "fresh", 8192, "gpt-4.1");
        defer source.deinit(a);
        try mergeOfficial(a, &listing, &source, id);
    }
    for ([_]bool{ true, false }) |manual| {
        try sandbox.root.writeMode(file_name, stale, true, 0o600);
        try std.testing.expectError(error.OutdatedMetadataCache, load(&sandbox.root));
        const bytes = try sandbox.root.read(a, file_name, 0, stale.len + 1);
        defer a.free(bytes.data);
        try std.testing.expectEqualStrings(stale, bytes.data);
        var rebuilt = try claimAt(&sandbox.root, all_mask, manual, 1000, .{});
        defer rebuilt.cache.deinit(a);
        try std.testing.expectEqual(all_mask, rebuilt.mask);
        try std.testing.expectEqual(@as(usize, 0), rebuilt.cache.directory.count);
        for (rebuilt.generations) |generation| try std.testing.expect(generation >= (@as(u64, 1) << 61));
        var published = try commitClaimedAt(&sandbox.root, all_mask, listing, rebuilt.generations, 1010);
        defer published.cache.deinit(a);
        try std.testing.expectEqual(all_mask, published.accepted);
        var reloaded = try load(&sandbox.root);
        defer reloaded.deinit(a);
        try std.testing.expectEqual(providers.Id.all.len, reloaded.directory.count);
        try std.testing.expectEqual(@as(?u32, 8192), reloaded.directory.rows[reloaded.directory.find(.deepseek, "fresh").?].tokens);
        // A claim taken before the rebuild can no longer publish.
        var delayed = try commitClaimedAt(&sandbox.root, all_mask, listing, first.generations, 1020);
        defer delayed.cache.deinit(a);
        try std.testing.expectEqual(@as(u8, 0), delayed.accepted);
        var after = try load(&sandbox.root);
        defer after.deinit(a);
        try std.testing.expectEqual(providers.Id.all.len, after.directory.count);
        try std.testing.expectEqual(@as(?u32, 8192), after.directory.rows[after.directory.find(.deepseek, "fresh").?].tokens);
    }
}
test "official effort metadata maps exact model IDs and protocol formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deepseek = try parseListing(
        a,
        "{\"data\":[{\"id\":\"deepseek-flash\",\"effort\":{\"supported_levels\":[\"low\",\"high\",\"max\"],\"default_level\":\"high\"}}]}",
        .deepseek,
    );
    const flash = testRow(&deepseek, .deepseek, "deepseek-flash").reasoning.?.declaration();
    try std.testing.expectEqual(thinking.Format.deepseek, flash.format);
    try std.testing.expectEqual(@as(usize, 4), flash.map.levels().count()); // includes protocol off toggle
    try std.testing.expectEqualStrings("max", flash.map.max.?);
    const anthropic = try parseListing(
        a,
        "{\"data\":[{\"id\":\"claude-haiku-5-5\",\"effort\":{\"supported_levels\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]}}]}",
        .opencode_go,
    );
    const haiku = testRow(&anthropic, .opencode_go, "claude-haiku-5-5").reasoning.?.declaration();
    try std.testing.expectEqual(thinking.Format.anthropic, haiku.format);
    try std.testing.expectEqualStrings("xhigh", haiku.map.xhigh.?);
    var unknown = try std.json.parseFromSlice(std.json.Value, a, "{\"supported_levels\":[\"ultra\"]}", .{});
    defer unknown.deinit();
    try std.testing.expectEqual(@as(?thinking.Declaration, null), try parseEffort(unknown.value, .deepseek, .chat));
    try std.testing.expectError(error.InvalidMetadata, parseEffort(.{ .string = "bad" }, .deepseek, .chat));
}
test "metadata listing tracks exact membership independently of capacity and provider" {
    const a = std.testing.allocator;
    var listing = try parseListing(a, "{\"data\":[{\"id\":\"minimax-m2.7\"},{\"id\":\"deepseek-flash\",\"context_window\":42},{\"id\":\"unknown\",\"context_window\":100}]}", .opencode_go);
    defer listing.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), listing.directory.count);
    try std.testing.expectEqual(@as(?bool, true), testRow(&listing, .opencode_go, "minimax-m2.7").available);
    try std.testing.expect(testRow(&listing, .opencode_go, "minimax-m2.7").tokens == null);
    try std.testing.expect(listing.directory.find(.deepseek, "deepseek-flash") == null);
    var absent = try parseListing(a, "{\"data\":[{\"id\":\"opencode-go/minimax-m2.7\"},{\"id\":\"MINIMAX-M2.7\"}]}", .opencode_go);
    defer absent.deinit(a);
    try std.testing.expect(absent.directory.find(.opencode_go, "minimax-m2.7") == null);
    var explicit_null = try parseListing(a, "{\"data\":[{\"id\":\"minimax-m2.7\",\"context_window\":null}]}", .opencode_go);
    defer explicit_null.deinit(a);
    try std.testing.expectEqual(@as(?bool, true), testRow(&explicit_null, .opencode_go, "minimax-m2.7").available);
    try std.testing.expect(testRow(&explicit_null, .opencode_go, "minimax-m2.7").tokens == null);
}
test "metadata empty official listing is authoritative and failed refresh preserves other providers" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var listing: Listing = .{};
    defer listing.deinit(std.testing.allocator);
    for (providers.Id.all) |id| {
        var source = try testOfficialListing(std.testing.allocator, id, "raw/id", 4096, "gpt-4o");
        defer source.deinit(std.testing.allocator);
        try mergeOfficial(std.testing.allocator, &listing, &source, id);
    }
    var original = try commit(&sandbox.root, all_mask, listing);
    defer original.deinit(std.testing.allocator);
    var unchanged = try commit(&sandbox.root, 0, .{});
    defer unchanged.deinit(std.testing.allocator);
    try std.testing.expectEqual(original.directory.count, unchanged.directory.count);
    var empty = try parseListing(std.testing.allocator, "{\"data\":[]}", .deepseek);
    defer empty.deinit(std.testing.allocator);
    var removed = try commit(&sandbox.root, bit(.deepseek), empty);
    defer removed.deinit(std.testing.allocator);
    for (providers.Id.all) |id| {
        const name = switch (id) {
            .openai => "gpt-4o",
            .bailian => "qwen-plus",
            else => "raw/id",
        };
        const row = removed.directory.rows[removed.directory.find(id, name).?];
        try std.testing.expectEqual(@as(?bool, id != .deepseek), row.available);
        try std.testing.expectEqual(if (id == .deepseek or id == .openai or id == .bailian) @as(?u32, null) else @as(?u32, 4096), row.tokens);
    }
    try std.testing.expect(hasDirectory(&removed, .deepseek));
    try std.testing.expect(findEntry(&removed, "deepseek/deepseek-flash") == null);
    var readback = try load(&sandbox.root);
    defer readback.deinit(std.testing.allocator);
    try std.testing.expectEqual(removed.directory.count, readback.directory.count);
    var claimed = try claim(&sandbox.root, all_mask, true);
    defer claimed.cache.deinit(std.testing.allocator);
    try std.testing.expectEqual(removed.directory.count, claimed.cache.directory.count);
    var before = try load(&sandbox.root);
    defer before.deinit(std.testing.allocator);
    var invalid = listing;
    invalid.directory = try listing.directory.clone(std.testing.allocator);
    defer invalid.deinit(std.testing.allocator);
    invalid.directory.rows[invalid.directory.find(.deepseek, "raw/id").?].tokens = 0;
    try std.testing.expectError(error.InvalidMetadata, commit(&sandbox.root, bit(.deepseek), invalid));
    var after = try load(&sandbox.root);
    defer after.deinit(std.testing.allocator);
    try std.testing.expectEqual(before.directory.count, after.directory.count);
    try std.testing.expectEqualDeep(before.refresh, after.refresh);
}
test "metadata rejects malformed availability and duplicate cache records without overwrite" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"deepseek-flash\",\"context_window\":null,\"available\":1}]}", .err = error.UnexpectedToken },
        .{ .body = "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"deepseek-flash\",\"context_window\":null,\"available\":\"true\"}]}", .err = error.UnexpectedToken },
        .{ .body = "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"deepseek-flash\",\"context_window\":null,\"available\":true,\"available\":false}]}", .err = error.DuplicateField },
        .{ .body = "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"deepseek-flash\",\"context_window\":null,\"available\":true},{\"provider\":\"deepseek\",\"id\":\"deepseek-flash\",\"context_window\":null,\"available\":false}]}", .err = error.InvalidMetadata },
    };
    for (cases) |case| {
        try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = file_name, .data = case.body });
        const before = try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{});
        try std.testing.expectError(case.err, claim(&sandbox.root, all_mask, true));
        try std.testing.expectError(case.err, commit(&sandbox.root, all_mask, .{}));
        try std.testing.expectEqual(before.inode, (try sandbox.root.dir.statFile(sandbox.root.io, file_name, .{})).inode);
        const bytes = try sandbox.root.read(std.testing.allocator, file_name, 0, case.body.len + 1);
        defer std.testing.allocator.free(bytes.data);
        try std.testing.expectEqualStrings(case.body, bytes.data);
    }
}
test "OpenRouter only imports text agent routes with valid context length and positive tool evidence" {
    const a = std.testing.allocator;
    var listing = try parseListing(a,
        \\{"data":[
        \\ {"id":"Org/path/Model:free","canonical_slug":"wrong","architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},"supported_parameters":["tools","reasoning"],"context_length":12000,"top_provider":{"max_completion_tokens":3000},"protocol":"anthropic","effort":{"supported_levels":["high"]},"pricing":{"prompt":"0.000001","completion":"0.000003"}},
        \\ {"id":"other/Model:free","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["tools"],"context_length":24000,"top_provider":{"max_completion_tokens":30000}},
        \\ {"id":"speech/in","architecture":{"input_modalities":["audio"],"output_modalities":["text"]},"supported_parameters":["tools"],"context_length":8192},
        \\ {"id":"image/out","architecture":{"input_modalities":["text"],"output_modalities":["image"]},"supported_parameters":["tools"],"context_length":8192},
        \\ {"id":"no-tools","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["tool_choice"],"context_length":8192},
        \\ {"id":"bad-tools","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["tools",true],"context_length":8192},
        \\ {"id":"no-modalities","architecture":{"modality":"text->text"},"supported_parameters":["tools"],"context_length":8192}]}
    , .openrouter);
    defer listing.deinit(a);
    try std.testing.expectEqual(bit(.openrouter), listing.directory_mask);
    try std.testing.expectEqual(@as(usize, 2), listing.directory.count);
    const entry = testRow(&listing, .openrouter, "Org/path/Model:free");
    try std.testing.expectEqual(@as(?bool, true), entry.available);
    try std.testing.expectEqual(Protocol.chat, entry.protocol);
    try std.testing.expectEqual(@as(?bool, true), entry.input_image);
    try std.testing.expectEqual(@as(?u32, 12000), entry.tokens);
    try std.testing.expectEqual(@as(?u32, 3000), entry.output_tokens);
    try std.testing.expect(entry.reasoning == null and entry.default_reasoning == null);
    try std.testing.expect(testRow(&listing, .openrouter, "other/Model:free").output_tokens == null);
    inline for (.{ "null", "-1", "0", "1", "1.5", "\"8192\"", "16777217" }) |bad| {
        var filtered = try parseListing(a, "{\"data\":[{\"id\":\"org/model\"," ++ openrouter_agent_fields ++ ",\"context_window\":9000,\"top_provider\":{\"context_length\":8192},\"context_length\":" ++ bad ++ "}]}", .openrouter);
        defer filtered.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), filtered.directory.count);
    }
}

test "OpenAI lists exact known text routes without importing invented capabilities" {
    const a = std.testing.allocator;
    var listing = try parseListing(a,
        \\{"data":[{"id":"gpt-4.1","protocol":"chat","context_window":1},{"id":"gpt-4o-2024-08-06"},{"id":"gpt-5.4-nano"},{"id":"text-embedding-3-small"},{"id":"gpt-unknown"}]}
    , .openai);
    defer listing.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), listing.directory.count);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", catalog.connection(.openai).api_key_env);
    const member = listing.directory.rows[listing.directory.find(.openai, "gpt-4.1").?];
    try std.testing.expect(member.available == true and member.tokens == null and member.protocol == .auto);
    var dev = try parseDev(a,
        \\{"openai":{"npm":"@ai-sdk/openai","models":{"gpt-4.1":{"limit":{"context":90000,"output":5000}},"text-embedding-3-small":{},"gpt-5":{"provider":{"npm":"@ai-sdk/anthropic"}}}}}
    );
    defer dev.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), dev.directory.count);
    try mergeDev(a, &listing, &dev);
    const cache: Cache = .{ .directory = listing.directory, .directory_mask = listing.directory_mask };
    const entry = dynamicEntry(&cache, .openai, "gpt-4.1").?;
    try std.testing.expectEqual(Protocol.responses, entry.model.protocol);
    try std.testing.expectEqual(@as(u32, 90000), entry.model.context_tokens);
    try std.testing.expectEqual(@as(?u32, 5000), entry.model.output_tokens);
    try std.testing.expect(capacityFor(&cache, entry) == null and entryDeclaration(&cache, entry) == null);
    try std.testing.expect(findEntry(&cache, "openai/gpt-5") == null);
    try std.testing.expectEqual(@as(u32, 128000), findEntry(&cache, "openai/gpt-4o-2024-08-06").?.model.context_tokens);
    try std.testing.expectEqual(Protocol.responses, findEntry(&cache, "openai/gpt-5.4-nano").?.model.protocol);
}

test "metadata official listing sends bearer credentials only to private endpoints" {
    try std.testing.expectEqualStrings("https://api.deepseek.com/models", listingUrl(.deepseek));
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/v1/models", listingUrl(.opencode_go));
    try std.testing.expectEqualStrings("https://opencode.ai/inference/v1/models", listingUrl(.opencode_zen));
    try std.testing.expectEqualStrings("synthetic-test-key", listingKey(.deepseek, "synthetic-test-key").?);
    try std.testing.expect(listingKey(.deepseek, null) == null);
    for ([_]providers.Id{ .opencode_go, .opencode_zen, .openrouter }) |id| {
        try std.testing.expect(listingKey(id, "synthetic-test-key") == null);
        try std.testing.expect(listingKey(id, "invalid\r\nkey") == null);
    }
}
test "models.dev profiles persist in current cache and automatic claims observe cooldown" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const body =
        \\{"deepseek":{"id":"deepseek","models":{"deepseek-flash":{"reasoning_options":[{"type":"toggle"},{"type":"effort","values":["high","max"]}],"provider":{"npm":"@ai-sdk/openai-compatible"}}}}}
    ;
    var listing = try parseDev(std.testing.allocator, body);
    defer listing.deinit(std.testing.allocator);
    try std.testing.expect(listing.dev_done);
    try std.testing.expectEqualStrings("off", testRow(&listing, .deepseek, "deepseek-flash").dev_reasoning.?.declaration().map.off.?);
    try std.testing.expectEqual(dev_bit, (try claim(&sandbox.root, dev_bit, false)).mask);
    var committed = try commit(&sandbox.root, 0, listing);
    defer committed.deinit(std.testing.allocator);
    var reloaded = try load(&sandbox.root);
    defer reloaded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("off", reloaded.directory.rows[reloaded.directory.find(.deepseek, "deepseek-flash").?].dev_reasoning.?.declaration().map.off.?);
    try std.testing.expect(reloaded.directory.rows[reloaded.directory.find(.deepseek, "deepseek-flash").?].reasoning == null);
    try std.testing.expect(reloaded.refresh[providers.Id.all.len].last_attempt_ms != null);
    var claim_result = try claim(&sandbox.root, dev_bit, false);
    defer claim_result.cache.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), claim_result.mask);
    // A failed later models.dev fetch does not erase the last successful profile.
    var unchanged = try commit(&sandbox.root, 0, .{});
    defer unchanged.deinit(std.testing.allocator);
    var after = try load(&sandbox.root);
    defer after.deinit(std.testing.allocator);
    try std.testing.expect(after.directory.rows[after.directory.find(.deepseek, "deepseek-flash").?].dev_reasoning != null);
}
test "models.dev loopback transport parses a catalog larger than old size limit" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const document =
        \\{"deepseek":{"id":"deepseek","models":{"deepseek-flash":{"reasoning_options":[{"type":"toggle"},{"type":"effort","values":["high","max"]}],"provider":{"npm":"@ai-sdk/openai-compatible"}}}}}
    ;
    // A valid catalog body larger than the former 512 KiB limit.
    const body = try a.alloc(u8, 512 * 1024 + document.len + 1);
    defer a.free(body);
    @memset(body, ' ');
    @memcpy(body[body.len - document.len ..], document);
    const response = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    defer a.free(response);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/api.json", .{server.socket.address.getPort()});
    defer a.free(url);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const cancel: p.Cancellation = .{};
    const req: Request = .{ .io = io, .env = &env, .timeout_ms = 5000, .cancel = &cancel };
    var tls = try MetadataTls.init(&env);
    defer tls.tmp.cleanup();
    var worker = try tls.serve(server, "/api.json", .public, response);
    defer worker.kill(io);
    const fetched = try fetchUrl(a, req, url, null);
    defer a.free(fetched);
    var listing = try parseDev(a, fetched);
    defer listing.deinit(a);
    try std.testing.expect((try worker.wait(io)).success());
    try std.testing.expect(listing.dev_done);
    try std.testing.expectEqualStrings("off", testRow(&listing, .deepseek, "deepseek-flash").dev_reasoning.?.declaration().map.off.?);
    // An incomplete response must still fail rather than silently truncate.
    var tiny = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var second = try tiny.listen(io, .{});
    defer second.deinit(io);
    const second_url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/api.json", .{second.socket.address.getPort()});
    defer a.free(second_url);
    const oversized_head = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n";
    var second_worker = try tls.serve(second, "/api.json", .public, oversized_head);
    defer second_worker.kill(io);
    try std.testing.expectError(error.IncompleteMetadata, fetchUrl(a, req, second_url, null));
    try std.testing.expect((try second_worker.wait(io)).success());
}
test "metadata current cache allocation failures release all parser scratch" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cacheAllocationCheck, .{});
}
test "metadata declaration identity never strips a provider prefix inside raw IDs" {
    var listing = try parseDev(std.testing.allocator,
        \\{"opencode-go":{"npm":"@ai-sdk/openai-compatible","models":{"raw/id":{"reasoning_options":[{"type":"effort","values":["low"]}]},"opencode-go/raw/id":{"reasoning_options":[{"type":"effort","values":["high"]}]}}}}
    );
    defer listing.deinit(std.testing.allocator);
    var official = try parseListing(std.testing.allocator, "{\"data\":[{\"id\":\"raw/id\"},{\"id\":\"opencode-go/raw/id\"}]}", .opencode_go);
    defer official.deinit(std.testing.allocator);
    try mergeOfficial(std.testing.allocator, &listing, &official, .opencode_go);
    const cache: Cache = .{ .directory = listing.directory, .directory_mask = bit(.opencode_go) };
    var config: cfg.Config = .{ .provider = catalog.connection(.opencode_go), .model = .{ .name = "opencode-go/raw/id", .protocol = .chat, .context_tokens = 32768 } };
    try std.testing.expectEqualStrings("high", declarationForConfig(&cache, config).?.map.high.?);
    config.model.name = "raw/id";
    try std.testing.expectEqualStrings("low", declarationForConfig(&cache, config).?.map.low.?);
    config.model.name = "opencode-go/opencode-go/raw/id";
    try std.testing.expect(declarationForConfig(&cache, config) == null);
    config.provider.kind = .deepseek;
    config.model.name = "raw/id";
    try std.testing.expect(declarationForConfig(&cache, config) == null);
    const exact = restoreEntry(&cache, .opencode_go, "opencode-go/raw/id").?;
    try std.testing.expectEqualStrings("opencode-go/raw/id", exact.model.name);
    try std.testing.expectEqualStrings("opencode-go/raw/id", findEntry(&cache, "opencode-go/opencode-go/raw/id").?.model.name);
}
test "provider reasoning source is fixed by verified provider" {
    const t = std.testing;
    for (providers.Id.all) |id| {
        var cache: Cache = .{};
        defer cache.deinit(t.allocator);
        const row = try cache.directory.upsert(t.allocator, id, "source-test");
        row.available = true;
        const protocol: Protocol = if (id == .deepseek or id == .openrouter or id == .bailian) .chat else .responses;
        const format: thinking.Format = if (id == .deepseek) .deepseek else .standard;
        row.protocol = protocol;
        row.dev_protocol = protocol;
        row.dev_present = true;
        row.reasoning = try directory.Profile.from(.{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .high = "high" } });
        row.dev_reasoning = try directory.Profile.from(.{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .low = "low" } });
        row.dev_context_tokens = 123456;
        row.dev_output_tokens = 8192;
        const entry = restoreEntry(&cache, id, "source-test").?;
        var config: cfg.Config = .{ .provider = catalog.connection(id), .model = entry.model };
        if (id == .openrouter or id == .bailian) {
            try t.expect(declarationForConfig(&cache, config) == null and entryDeclaration(&cache, entry) == null);
            try t.expect(contextFor(&cache, entry) == null and outputFor(&cache, entry) == null);
            continue;
        }
        const official = id == .deepseek or id == .openai_codex;
        const selected = declarationForConfig(&cache, config).?;
        const selected_entry = entryDeclaration(&cache, entry).?;
        if (official) {
            try t.expectEqualStrings("high", selected.map.high.?);
            try t.expectEqualStrings("high", selected_entry.map.high.?);
            try t.expect(selected.map.low == null);
            row.dev_reasoning = null;
            try t.expectEqualStrings("high", declarationForConfig(&cache, config).?.map.high.?);
            row.dev_reasoning = try directory.Profile.from(.{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .low = "low" } });
            row.reasoning = null;
        } else {
            try t.expectEqualStrings("low", selected.map.low.?);
            try t.expectEqualStrings("low", selected_entry.map.low.?);
            try t.expect(selected.map.high == null);
            row.dev_reasoning = null;
        }
        try t.expect(declarationForConfig(&cache, config) == null);
        try t.expect(entryDeclaration(&cache, entry) == null);
        config.model.reasoning = .{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .high = "user-high" } };
        config.model.reasoning_source = .explicit;
        applyReasoning(&cache, &config);
        try t.expectEqualStrings("user-high", config.model.reasoning.?.map.high.?);
        row.reasoning = try directory.Profile.from(.{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .high = "high" } });
        row.dev_reasoning = try directory.Profile.from(.{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .low = "low" } });
        try t.expect(declarationForConfig(&cache, config) != null);
        config.model.name = "wrong-id";
        try t.expect(declarationForConfig(&cache, config) == null);
        config.model.name = "source-test";
        config.provider.base_url = "https://invalid.example/v1";
        try t.expect(declarationForConfig(&cache, config) == null);
        config.provider = catalog.connection(id);
        config.provider.kind = if (id == .deepseek) .opencode_go else .deepseek;
        try t.expect(declarationForConfig(&cache, config) == null);
        config.provider = catalog.connection(id);
        config.model.protocol = if (protocol == .chat) .responses else .chat;
        try t.expect(declarationForConfig(&cache, config) == null);
        if (id == .deepseek) {
            try t.expectEqual(@as(?u32, 123456), contextFor(&cache, entry));
            try t.expectEqual(@as(?u32, 8192), outputFor(&cache, entry));
        }
    }
}
test "provider reasoning source official route ignores public protocol" {
    const t = std.testing;
    for ([_]providers.Id{ .deepseek, .openai_codex }) |id| {
        var cache: Cache = .{};
        defer cache.deinit(t.allocator);
        const row = try cache.directory.upsert(t.allocator, id, "route-test");
        const protocol: Protocol = if (id == .deepseek) .chat else .responses;
        const format: thinking.Format = if (id == .deepseek) .deepseek else .standard;
        const official = try directory.Profile.from(.{ .format = format, .map = .{ .off = if (id == .deepseek) "off" else "none", .high = "high" } });
        row.reasoning = official;
        row.dev_protocol = .anthropic;
        row.dev_reasoning = try directory.Profile.from(.{ .format = .anthropic, .map = .{ .off = "disabled", .low = "low" } });
        var config: cfg.Config = .{ .provider = catalog.connection(id), .model = .{ .name = "route-test", .protocol = protocol, .context_tokens = 65536 } };
        var selected = declarationForConfig(&cache, config).?;
        try t.expectEqual(format, selected.format);
        try t.expectEqualStrings("high", selected.map.high.?);
        try t.expect(selected.map.low == null);
        row.dev_protocol = .auto;
        row.dev_reasoning = null;
        selected = declarationForConfig(&cache, config).?;
        try t.expectEqual(format, selected.format);
        try t.expectEqualStrings("high", selected.map.high.?);
        row.dev_protocol = .chat;
        row.dev_reasoning = try directory.Profile.from(.{ .format = if (id == .deepseek) .deepseek else .standard, .map = .{ .off = if (id == .deepseek) "off" else "none", .low = "low" } });
        row.reasoning = null;
        try t.expect(declarationForConfig(&cache, config) == null);
        row.reasoning = official;
        selected = declarationForConfig(&cache, config).?;
        try t.expectEqual(format, selected.format);
        try t.expectEqualStrings("high", selected.map.high.?);
        config.model.protocol = if (id == .deepseek) .responses else .chat;
        try t.expect(declarationForConfig(&cache, config) == null);
    }
}
test "provider reasoning source ignores stale public cache and public refresh for DeepSeek" {
    const t = std.testing;
    var cache = try parseCache(t.allocator,
        \\{"version":17,"models":[{"provider":"deepseek","id":"refresh-test","protocol":"chat","dev_protocol":"chat","dev_present":true,"dev_reasoning":{"format":"deepseek","map":{"off":"off","low":"low"}}}]}
    );
    defer cache.deinit(t.allocator);
    var listing: Listing = .{ .directory = try cache.directory.clone(t.allocator) };
    defer listing.deinit(t.allocator);
    const entry = restoreEntry(&cache, .deepseek, "refresh-test").?;
    try t.expect(entryDeclaration(&cache, entry) == null);
    const row = &listing.directory.rows[listing.directory.find(.deepseek, "refresh-test").?];
    row.reasoning = try directory.Profile.from(.{ .format = .deepseek, .map = .{ .off = "off", .high = "high" } });
    var public: Listing = .{ .dev_done = true };
    defer public.deinit(t.allocator);
    const fresh = try public.directory.upsert(t.allocator, .deepseek, "refresh-test");
    fresh.dev_present = true;
    fresh.dev_protocol = .chat;
    fresh.dev_reasoning = try directory.Profile.from(.{ .format = .deepseek, .map = .{ .off = "off", .max = "max" } });
    try mergeDev(t.allocator, &listing, &public);
    const refreshed: Cache = .{ .directory = listing.directory };
    const declaration = entryDeclaration(&refreshed, entry).?;
    try t.expectEqualStrings("high", declaration.map.high.?);
    try t.expect(declaration.map.low == null and declaration.map.max == null);
}

test "Bailian v21 refreshes the filtered public list without resetting unrelated timers" {
    const t = std.testing;
    var cache = try parseCache(t.allocator,
        \\{"version":21,"directory_mask":96,"refresh":[{},{},{},{},{},
        \\ {"generation":1,"last_attempt_ms":100,"last_success_ms":101,"successful":true},
        \\ {"generation":2,"last_attempt_ms":100,"last_success_ms":101,"successful":true},{}]}
    );
    defer cache.deinit(t.allocator);
    try t.expectEqual(bit(.bailian), eligible(&cache, bit(.openrouter) | bit(.bailian), 102, .{}));
    try t.expectEqual(@as(u64, 2), cache.refresh[@backingInt(providers.Id.bailian)].generation);
}

test "Bailian workspace pages retain every ID and only declare verified text tool routes" {
    const t = std.testing;
    const a = t.allocator;
    const workspace = try providers.BailianWorkspace.parse("llm-example");
    var listing: Listing = .{ .directory_mask = bit(.bailian), .workspace = workspace };
    defer listing.deinit(a);
    const first =
        \\{"success":true,"output":{"total":3,"page_no":1,"page_size":2,"models":[
        \\ {"model":"org/new","features":["function-calling"],"capabilities":["TG"],"model_info":{"context_window":55555,"max_output_tokens":4096}},
        \\ {"model":"embedding","features":[],"capabilities":["TG"],"model_info":{"context_window":8192}}]}}
    ;
    const last =
        \\{"success":true,"output":{"total":3,"page_no":2,"page_size":2,"models":[{"model":"qwen-plus"}]}}
    ;
    try t.expectEqual(@as(usize, 3), try addWorkspacePage(a, &listing, first, 1));
    try t.expectError(error.InvalidMetadata, addWorkspacePage(a, &listing, first, 2));
    try t.expectError(error.InvalidMetadata, addWorkspacePage(a, &listing, first, 1));
    try t.expectError(error.InvalidMetadata, addWorkspacePage(a, &listing,
        \\{"success":true,"output":{"total":3,"page_no":2,"models":[]}}
    , 2));
    try t.expectEqual(@as(usize, 3), try addWorkspacePage(a, &listing, last, 2));
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var published = try commit(&sandbox.root, bit(.bailian), listing);
    published.deinit(a);
    var cache = try load(&sandbox.root);
    defer cache.deinit(a);
    try t.expectEqualDeep(workspace, cache.workspace);
    try t.expectEqual(@as(usize, 3), cache.directory.count);
    const entry = findEntry(&cache, "bailian/org/new").?;
    try t.expectEqual(Protocol.chat, entry.model.protocol);
    try t.expectEqual(@as(u32, 55555), entry.model.context_tokens);
    try t.expectEqual(@as(u32, 4096), entry.model.output_tokens.?);
    try t.expect(findEntry(&cache, "bailian/embedding").?.model.protocol == .auto);
    try t.expect(!hasDirectory(cache.forConnection(catalog.connection(.bailian)), .bailian));
}
