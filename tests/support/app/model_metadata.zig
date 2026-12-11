// Test-only origin. The child inherits the already-bound loopback listener;
// no port race, host lookup, live credential, or plaintext transport exception.
const MetadataTls = struct {
    tmp: std.testing.TmpDir,

    fn init(env: *std.process.Environ.Map) !MetadataTls {
        const io = std.testing.io;
        const a = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const r = try std.process.run(a, io, .{
            .argv = &.{ "/usr/bin/openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1", "-out", "cert.pem", "-keyout", "key.pem" },
            .cwd = .{ .dir = tmp.dir },
            .environ_map = env,
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } },
        });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        if (!r.term.success()) return error.MetadataTlsKeygenFailed;
        const path = try tmp.dir.realPathFileAlloc(io, "cert.pem", a);
        defer a.free(path);
        try env.put("CURL_CA_BUNDLE", path);
        return .{ .tmp = tmp };
    }

    fn serve(self: *MetadataTls, listener: std.Io.net.Server, path: []const u8, auth: enum { public, key, codex }, response: []const u8) !std.process.Child {
        const io = std.testing.io;
        try self.tmp.dir.writeFile(io, .{ .sub_path = "response", .data = response });
        var empty = std.process.Environ.Map.init(std.testing.allocator);
        defer empty.deinit();
        const script =
            \\import socket, ssl, sys
            \\from pathlib import Path
            \\path, auth = sys.argv[1:]
            \\ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            \\ctx.load_cert_chain('cert.pem', 'key.pem')
            \\with socket.socket(fileno=0) as listener:
            \\    assert listener.getsockname()[0] == '127.0.0.1'
            \\    listener.settimeout(5)
            \\    raw, _ = listener.accept()
            \\    raw.settimeout(5)
            \\    with ctx.wrap_socket(raw, server_side=True) as conn:
            \\        data = b''
            \\        while b'\r\n\r\n' not in data:
            \\            chunk = conn.recv(2048)
            \\            assert chunk and len(data) + len(chunk) <= 8192
            \\            data += chunk
            \\        lines = data.decode('ascii').split('\r\n')
            \\        assert lines[0] == 'GET ' + path + ' HTTP/1.1'
            \\        headers = [line.lower() for line in lines[1:] if line]
            \\        assert 'accept-encoding: identity' in headers and 'accept: application/json' in headers
            \\        assert 'user-agent: thinagent-metadata-check/1.0' in headers
            \\        expected = [] if auth == 'public' else ['authorization: bearer ' + ('fake-token' if auth == 'codex' else 'synthetic-test-key')]
            \\        assert [h for h in headers if h.startswith('authorization:')] == expected
            \\        if auth == 'codex':
            \\            assert 'chatgpt-account-id: fake-account' in headers and 'originator: thin' in headers
            \\        conn.sendall(Path('response').read_bytes())
            \\        try: conn.unwrap().close()
            \\        except OSError: pass  # close_notify was sent; peer may already be closed
        ;
        return std.process.spawn(io, .{
            .argv = &.{ "/usr/bin/python3", "-I", "-c", script, path, @tagName(auth) },
            .cwd = .{ .dir = self.tmp.dir },
            .environ_map = &empty,
            .stdin = .{ .file = .{ .handle = listener.socket.handle, .flags = .{ .nonblocking = false } } },
            .stdout = .ignore,
        });
    }
};

const openrouter_agent_fields = "\"architecture\":{\"input_modalities\":[\"text\"],\"output_modalities\":[\"text\"]},\"supported_parameters\":[\"tools\"]";

fn testOfficialListing(a: std.mem.Allocator, id: providers.Id, comptime name: []const u8, comptime context: u32, comptime openai_name: []const u8) !Listing {
    const n = std.fmt.comptimePrint("{d}", .{context});
    return parseListing(a, switch (id) {
        .openai => "{\"data\":[{\"id\":\"" ++ openai_name ++ "\"}]}",
        .openai_codex => "{\"models\":[{\"slug\":\"" ++ name ++ "\",\"visibility\":\"list\",\"context_window\":" ++ n ++ "}]}",
        .openrouter => "{\"data\":[{\"id\":\"" ++ name ++ "\",\"context_length\":" ++ n ++ "," ++ openrouter_agent_fields ++ "}]}",
        else => "{\"data\":[{\"id\":\"" ++ name ++ "\",\"context_window\":" ++ n ++ "}]}",
    }, id);
}

fn testRow(listing: *const Listing, id: providers.Id, name: []const u8) directory.Record {
    return listing.directory.rows[listing.directory.find(id, name).?];
}

fn testRoot(dir: std.Io.Dir) !fs.Root {
    var buffer: [4096]u8 = undefined;
    const len = try dir.realPath(std.testing.io, &buffer);
    return fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..len]);
}

fn cacheAllocationCheck(a: std.mem.Allocator) !void {
    var cache = try parseCache(a,
        \\{"version":17,"directory_mask":1,"models":[{"provider":"deepseek","id":"deepseek/raw/id","context_window":131072,"available":true,"protocol":"chat","reasoning":{"format":"deepseek","map":{"off":"off","high":"high"}},"dev_protocol":"chat","dev_present":true,"dev_output_tokens":8192,"dev_context_tokens":262144}],"refresh":[{"generation":7,"last_attempt_ms":10,"last_success_ms":11,"successful":true},{},{},{},{}]}
    );
    defer cache.deinit(a);
    try std.testing.expectEqualStrings("deepseek/raw/id", cache.directory.name(0));
    try std.testing.expectEqual(@as(u64, 7), cache.refresh[0].generation);
}
