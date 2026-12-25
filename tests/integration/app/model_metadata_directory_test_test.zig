test "independent generations preserve post-claim cooldown" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    try sandbox.root.writeMode(m.file_name,
        \\{"version":17,"models":[{"provider":"opencode_go","id":"raw/id","dev_protocol":"anthropic","dev_present":true,"dev_context_tokens":1000000}],"refresh":[{"generation":11},{"generation":12},{"generation":13},{},{"generation":14,"last_success_ms":800,"successful":false}]}
    , true, 0o600);
    var migrated = try m.load(&sandbox.root);
    defer migrated.deinit(t.allocator);
    try t.expectEqual(@as(?u32, 1000000), migrated.directory.rows[0].dev_context_tokens);
    const dev = cfg.providers.Id.all.len;
    try t.expectEqual(m.Refresh{}, migrated.refresh[@backingInt(cfg.providers.Id.openai)]);
    try t.expectEqual(@as(u64, 14), migrated.refresh[dev].generation);
    try t.expectEqual(@as(?u64, 800), migrated.refresh[dev].last_success_ms);
    var claimed = try m.claimAt(&sandbox.root, m.dev_bit, false, 1000, .{});
    defer claimed.cache.deinit(t.allocator);
    try t.expectEqual(m.dev_bit, claimed.mask);
    try t.expectEqual(@as(u64, 15), claimed.generations[dev]);
    for (0..3) |index| try t.expectEqual(@as(u64, 11) + index, claimed.generations[index]);
    // No successful publication: the persisted attempt still enforces cooldown.
    try t.expectEqual(@as(u8, 0), try claimMask(&sandbox.root, m.dev_bit, false, 1001, .{}));
    var public = try m.parseDev(t.allocator,
        \\{"opencode-go":{"npm":"@ai-sdk/anthropic","models":{"claude-haiku-5-5":{"limit":{"context":1000000}}}}}
    );
    defer public.deinit(t.allocator);
    var stale_generations = claimed.generations;
    stale_generations[dev] = 14;
    var stale = try m.commitClaimedAt(&sandbox.root, 0, public, stale_generations, 1010);
    defer stale.cache.deinit(t.allocator);
    try t.expectEqual(@as(u8, 0), stale.accepted);
    try t.expectEqual(@as(?u32, 1000000), stale.cache.directory.rows[0].dev_context_tokens);
    var invalid = public;
    invalid.directory = try public.directory.clone(t.allocator);
    defer invalid.deinit(t.allocator);
    invalid.directory.rows[0].dev_context_tokens = 16777217;
    try t.expectError(error.InvalidMetadata, m.commitClaimedAt(&sandbox.root, 0, invalid, claimed.generations, 1020));
    var unchanged = try m.load(&sandbox.root);
    defer unchanged.deinit(t.allocator);
    try t.expectEqualDeep(claimed.cache.refresh, unchanged.refresh);
    var cooldown_again = try m.claimAt(&sandbox.root, m.dev_bit, false, 1021, .{});
    defer cooldown_again.cache.deinit(t.allocator);
    try t.expectEqual(@as(u8, 0), cooldown_again.mask);
    var published = try m.commitClaimedAt(&sandbox.root, 0, public, claimed.generations, 1030);
    defer published.cache.deinit(t.allocator);
    try t.expectEqual(m.dev_bit, published.accepted);
    var loaded = try m.load(&sandbox.root);
    defer loaded.deinit(t.allocator);
    try t.expectEqualDeep(published.cache.refresh, loaded.refresh);
    try t.expectEqual(published.cache.directory.count, loaded.directory.count);
    const entry = m.restoreEntry(&loaded, .opencode_go, "claude-haiku-5-5").?;
    try t.expectEqual(@as(?u32, 1000000), m.contextFor(&loaded, entry));
}
test "publication generations reject delayed sources independently and distinguish same-ms claims" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const official = m.bit(.deepseek);
    const both = official | m.dev_bit;
    var old = try m.claimAt(&sandbox.root, both, true, 1000, .{});
    defer old.cache.deinit(t.allocator);
    var newer = try m.claimAt(&sandbox.root, official, true, 1000, .{});
    defer newer.cache.deinit(t.allocator);
    try t.expectEqual(old.generations[0] + 1, newer.generations[0]);
    var fresh = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"fresh\",\"context_window\":65536}]}", .deepseek);
    defer fresh.deinit(t.allocator);
    var published = try m.commitClaimedAt(&sandbox.root, official, fresh, newer.generations, 1010);
    defer published.cache.deinit(t.allocator);
    try t.expectEqual(official, published.accepted);
    var delayed = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"obsolete\",\"context_window\":32768}]}", .deepseek);
    defer delayed.deinit(t.allocator);
    var clear_source = try m.parseDev(t.allocator, "{}");
    defer clear_source.deinit(t.allocator);
    try m.mergeDev(t.allocator, &delayed, &clear_source);
    var result = try m.commitClaimedAt(&sandbox.root, official, delayed, old.generations, 2000);
    defer result.cache.deinit(t.allocator);
    try t.expectEqual(m.dev_bit, result.accepted);
    try t.expect(result.cache.directory.find(.deepseek, "obsolete") == null);
    try t.expect(result.cache.directory.rows[result.cache.directory.find(.deepseek, "fresh").?].available == true);
    try t.expectEqual(@as(?u64, 1010), result.cache.refresh[0].last_success_ms);
    try t.expectEqual(@as(?u64, 2000), result.cache.refresh[cfg.providers.Id.all.len].last_success_ms);
    // The opposite ordering must not let a stale public result block official.
    var a_claim = try m.claimAt(&sandbox.root, both, true, 3000, .{});
    defer a_claim.cache.deinit(t.allocator);
    var b_claim = try m.claimAt(&sandbox.root, m.dev_bit, true, 3000, .{});
    defer b_claim.cache.deinit(t.allocator);
    var public_listing = try m.parseDev(t.allocator,
        \\{"deepseek":{"npm":"@ai-sdk/openai-compatible","models":{"fresh":{"limit":{"context":262144,"output":8192}}}}}
    );
    defer public_listing.deinit(t.allocator);
    var public_result = try m.commitClaimedAt(&sandbox.root, 0, public_listing, b_claim.generations, 3010);
    defer public_result.cache.deinit(t.allocator);
    fresh.dev_done = true;
    var independent = try m.commitClaimedAt(&sandbox.root, official, fresh, a_claim.generations, 4000);
    defer independent.cache.deinit(t.allocator);
    try t.expectEqual(official, independent.accepted);
    const retained_public = independent.cache.directory.rows[independent.cache.directory.find(.deepseek, "fresh").?];
    try t.expectEqual(@as(?u32, 262144), retained_public.dev_context_tokens);
    try t.expectEqual(@as(?u32, 8192), retained_public.dev_output_tokens);
    try t.expectEqual(@as(?u64, 3010), independent.cache.refresh[cfg.providers.Id.all.len].last_success_ms);
    try t.expectEqual(@as(?u64, 4000), independent.cache.refresh[0].last_success_ms);
}
test "publication current generation strict tokens exhaustion and durable timing" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    for ([_][]const u8{ "\"1\"", "1.0", "1e3", "-1", "9223372036854775808", "null" }) |token| {
        const body = try std.fmt.allocPrint(t.allocator, "{{\"version\":17,\"refresh\":[{{\"generation\":{s}}},{{}},{{}},{{}},{{}}]}}", .{token});
        defer t.allocator.free(body);
        try sandbox.root.writeMode(m.file_name, body, true, 0o600);
        if (m.load(&sandbox.root)) |_| return error.AcceptedInvalidGeneration else |_| {}
    }
    const exhausted = "{\"version\":17,\"refresh\":[{\"generation\":9223372036854775807},{},{},{},{}]}";
    try sandbox.root.writeMode(m.file_name, exhausted, true, 0o600);
    var before = try m.load(&sandbox.root);
    defer before.deinit(t.allocator);
    try t.expectError(error.MetadataGenerationExhausted, m.claimAt(&sandbox.root, m.bit(.deepseek) | m.dev_bit, true, 1000, .{}));
    var after = try m.load(&sandbox.root);
    defer after.deinit(t.allocator);
    try t.expectEqualDeep(before.refresh, after.refresh);
    try t.expectEqual(before.directory.count, after.directory.count);
    try sandbox.root.writeMode(m.file_name, "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"deepseek-flash\",\"context_window\":65536,\"available\":true}],\"refresh\":[{\"last_attempt_ms\":100,\"last_success_ms\":110,\"successful\":true},{},{},{},{}]}", true, 0o600);
    var claimed = try m.claimAt(&sandbox.root, m.bit(.deepseek), true, 120, .{});
    defer claimed.cache.deinit(t.allocator);
    try t.expectEqual(@as(u64, 1), claimed.generations[0]);
    try t.expectEqual(@as(?u64, 110), claimed.cache.refresh[0].last_success_ms);
    try t.expectEqual(@as(?u32, 65536), claimed.cache.directory.rows[0].tokens);
}
test "refresh timing exact TTL cooldown restart independent manual rollback" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const official = m.bit(.deepseek);
    const both = official | m.dev_bit;
    const policy: m.Policy = .{ .ttl_ms = 400, .cooldown_ms = 50 };
    try t.expectEqual(both, try claimMask(&sandbox.root, both, false, 1000, policy));
    // Reload/second process observes the durable pre-launch claim.
    try t.expectEqual(@as(u8, 0), try claimMask(&sandbox.root, both, false, 1049, policy));
    var listing = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"deepseek-flash\",\"context_window\":131072}]}", .deepseek);
    defer listing.deinit(t.allocator);
    var cache = try m.commitAt(&sandbox.root, official, listing, 1010);
    defer cache.deinit(t.allocator);
    try t.expectEqual(@as(u8, 0), m.eligible(&cache, both, 1049, policy));
    try t.expectEqual(m.dev_bit, m.eligible(&cache, both, 1050, policy));
    try t.expectEqual(m.dev_bit, try claimMask(&sandbox.root, both, false, 1050, policy));
    // Failure keeps successful capabilities and last-success time.
    cache.deinit(t.allocator);
    cache = try m.commitAt(&sandbox.root, 0, .{}, 1051);
    try t.expectEqual(@as(?u32, 131072), cache.directory.rows[0].tokens);
    try t.expectEqual(@as(?u64, 1010), cache.refresh[0].last_success_ms);
    try t.expectEqual(@as(u8, 0), m.eligible(&cache, official, 1409, policy));
    try t.expectEqual(official, m.eligible(&cache, official, 1410, policy));
    try t.expectEqual(official, try claimMask(&sandbox.root, official, true, 1060, policy));
    try t.expectEqual(@as(u8, 0), try claimMask(&sandbox.root, official, false, 1109, policy));
    try t.expectEqual(official, try claimMask(&sandbox.root, official, false, 1110, policy));
    // Clock rollback grants one repair, then observes cooldown even on restart.
    try t.expectEqual(official, try claimMask(&sandbox.root, official, false, 500, policy));
    cache.deinit(t.allocator);
    cache = try m.load(&sandbox.root);
    try t.expect(cache.refresh[0].last_success_ms == null);
    try t.expectEqual(@as(u8, 0), try claimMask(&sandbox.root, official, false, 500, policy));
    try t.expectEqual(@as(u8, 0), try claimMask(&sandbox.root, official, false, 549, policy));
    try t.expectEqual(official, try claimMask(&sandbox.root, official, false, 550, policy));
}
test "refresh timing default deadlines and public success are independent" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const official = m.bit(.deepseek);
    const both = official | m.dev_bit;
    _ = try claimMask(&sandbox.root, both, false, 0, .{});
    var cache = try m.commitAt(&sandbox.root, 0, .{ .dev_done = true }, 10);
    defer cache.deinit(t.allocator);
    try t.expectEqual(@as(?u64, 10), cache.refresh[cfg.providers.Id.all.len].last_success_ms);
    try t.expect(cache.refresh[0].last_success_ms == null);
    try t.expectEqual(@as(u8, 0), m.eligible(&cache, both, 299999, .{}));
    try t.expectEqual(official, m.eligible(&cache, both, 300000, .{}));
    try t.expectEqual(official, m.eligible(&cache, both, 14400009, .{}));
    try t.expectEqual(both, m.eligible(&cache, both, 14400010, .{}));
}
test "refresh timing timestamps require bounded nonnegative integer JSON tokens" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    for ([_][]const u8{ "\"123\"", "1.0", "1e3", "-1", "253402300800000" }) |token| {
        const body = try std.fmt.allocPrint(t.allocator, "{{\"version\":17,\"refresh\":[{{\"last_attempt_ms\":{s}}},{{}},{{}},{{}},{{}}]}}", .{token});
        defer t.allocator.free(body);
        try sandbox.root.writeMode(m.file_name, body, true, 0o600);
        if (m.load(&sandbox.root)) |_| return error.AcceptedInvalidTimestamp else |_| {}
    }
    try sandbox.root.writeMode(m.file_name, "{\"version\":17,\"refresh\":[{\"last_attempt_ms\":0},{\"last_success_ms\":253402300799999},{},{},{}]}", true, 0o600);
    var valid = try m.load(&sandbox.root);
    defer valid.deinit(t.allocator);
    try t.expectEqual(@as(?u64, 0), valid.refresh[0].last_attempt_ms);
    try t.expectEqual(@as(?u64, m.max_timestamp_ms), valid.refresh[1].last_success_ms);
}
test "Codex cache and independent source generation preserve authenticated listing" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const codex = m.bit(.openai_codex);
    var old = try m.claimAt(&sandbox.root, codex | m.dev_bit, true, 10, .{});
    defer old.cache.deinit(t.allocator);
    var newer = try m.claimAt(&sandbox.root, codex, true, 10, .{});
    defer newer.cache.deinit(t.allocator);
    var listing = try m.parseListing(t.allocator,
        \\{"models":[{"slug":"new/id","visibility":"list","supported_in_api":false,"default_reasoning_level":"high","input_modalities":["text","image"],"context_window":0,"max_context_window":64000,"supported_reasoning_levels":[{"effort":"none","description":""},{"effort":"high","description":""},{"effort":"future","description":""}]}]}
    , .openai_codex);
    defer listing.deinit(t.allocator);
    var stale = try m.commitClaimedAt(&sandbox.root, codex, listing, old.generations, 11);
    defer stale.cache.deinit(t.allocator);
    try t.expectEqual(@as(u8, 0), stale.accepted);
    var saved = try m.commitClaimedAt(&sandbox.root, codex, listing, newer.generations, 12);
    defer saved.cache.deinit(t.allocator);
    var loaded = try m.load(&sandbox.root);
    defer loaded.deinit(t.allocator);
    const entry = m.dynamicEntry(&loaded, .openai_codex, "new/id").?;
    try t.expectEqual(@as(?u32, 64000), m.contextFor(&loaded, entry));
    try t.expect(m.outputFor(&loaded, entry) == null);
    const row = loaded.directory.rows[loaded.directory.find(.openai_codex, "new/id").?];
    try t.expectEqual(@as(?bool, true), row.input_image);
    try t.expectEqual(@as(?@import("../presentation/activity.zig").ReasoningEffort, .high), row.default_reasoning);
    try t.expectEqualStrings("none", row.reasoning.?.declaration().map.off.?);
    try t.expectEqual(@as(?u64, 12), saved.cache.refresh[3].last_success_ms);
    try t.expectEqual(@as(?u64, null), saved.cache.refresh[cfg.providers.Id.all.len].last_success_ms);
    var empty = try m.parseListing(t.allocator, "{\"models\":[]}", .openai_codex);
    defer empty.deinit(t.allocator);
    var gone = try m.commitAt(&sandbox.root, codex, empty, 13);
    defer gone.deinit(t.allocator);
    try t.expect(m.dynamicEntry(&gone, .openai_codex, "new/id") == null);
}
test "output exact public routes roundtrip precedence omission and identity" {
    const catalog = @import("provider_catalog.zig");
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const body =
        \\{"deepseek":{"npm":"@ai-sdk/openai-compatible","models":{"same":{"limit":{"context":999999,"output":8192}}}},"opencode-go":{"npm":"@ai-sdk/anthropic","models":{"same":{"limit":{"output":16384}}}},"opencode":{"npm":"@ai-sdk/openai","models":{"same":{"limit":{"output":32768}}}}}
    ;
    var dev = try m.parseDev(t.allocator, body);
    defer dev.deinit(t.allocator);
    var official = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same\",\"protocol\":\"chat\",\"max_tokens\":12345}]}", .deepseek);
    defer official.deinit(t.allocator);
    try t.expect(official.directory.rows[0].output_tokens == null);
    official.directory.rows[0].output_tokens = 4096; // Synthetic verified official capability.
    try m.mergeOfficial(t.allocator, &dev, &official, .deepseek);
    try t.expectEqual(@as(?u32, 8192), dev.directory.rows[0].dev_output_tokens);
    var cache = try m.commit(&sandbox.root, m.bit(.deepseek), dev);
    defer cache.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.load(&sandbox.root);
    for (legacyProviders) |id| {
        const entry = m.restoreEntry(&cache, id, "same").?;
        const expected: u32 = switch (id) {
            .deepseek => 4096,
            .opencode_go => 16384,
            .opencode_zen => 32768,
            .openai_codex, .openai, .openrouter, .bailian => return error.UnexpectedFixtureProvider,
        };
        try t.expectEqual(@as(?u32, expected), m.outputFor(&cache, entry));
        try t.expectEqual(@as(?u32, expected), entry.model.output_tokens);
        try t.expectEqual(.metadata, entry.model.output_source);
        var incompatible = entry;
        incompatible.model.protocol = if (entry.model.protocol == .chat) .anthropic else .chat;
        try t.expect(m.outputFor(&cache, incompatible) == null);
        var config: cfg.Config = .{ .provider = catalog.connection(id), .model = entry.model };
        m.applyOutput(&cache, &config);
        try t.expectEqual(@as(?u32, expected), config.model.output_tokens);
        config.model.protocol = if (entry.model.protocol == .chat) .anthropic else .chat;
        m.applyOutput(&cache, &config);
        try t.expect(config.model.output_tokens == null);
        config.model = entry.model;
        config.provider = .{ .base_url = "https://custom.invalid/v1" };
        m.applyOutput(&cache, &config);
        try t.expect(config.model.output_tokens == null);
        config.provider.kind = id;
        m.applyOutput(&cache, &config);
        try t.expect(config.model.output_tokens == null);
        config.provider = catalog.connection(id);
        config.provider.kind = if (id == .deepseek) .opencode_go else .deepseek;
        m.applyOutput(&cache, &config);
        try t.expect(config.model.output_tokens == null);
        config.model.output_tokens = 123;
        config.model.output_source = .explicit;
        m.applyOutput(&cache, &config);
        try t.expectEqual(@as(?u32, 123), config.model.output_tokens);
    }
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, .{}); // Failed refresh keeps both sources.
    try t.expectEqual(@as(?u32, 32768), m.outputFor(&cache, m.restoreEntry(&cache, .opencode_zen, "same").?));
    var replacement = try m.parseDev(t.allocator,
        \\{"opencode":{"npm":"@ai-sdk/openai","models":{"same":{"limit":{"context":99999}}}}}
    );
    defer replacement.deinit(t.allocator);
    try m.mergeDev(t.allocator, &dev, &replacement);
    try t.expect(dev.directory.rows[dev.directory.find(.opencode_zen, "same").?].dev_output_tokens == null);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, replacement);
    try t.expect(m.outputFor(&cache, m.restoreEntry(&cache, .opencode_zen, "same").?) == null);
    replacement.deinit(t.allocator);
    replacement = try m.parseDev(t.allocator, "{}");
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, replacement);
    try t.expect(m.outputFor(&cache, m.restoreEntry(&cache, .opencode_zen, "same").?) == null);
    try t.expectEqual(@as(?u32, 4096), m.outputFor(&cache, m.restoreEntry(&cache, .deepseek, "same").?));
    official.deinit(t.allocator);
    official = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same\",\"protocol\":\"chat\"}]}", .deepseek);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, m.bit(.deepseek), official);
    try t.expect(m.outputFor(&cache, m.restoreEntry(&cache, .deepseek, "same").?) == null);
}
test "output official protocol cannot authorize a conflicting public route" {
    const catalog = @import("provider_catalog.zig");
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var listing = try m.parseDev(t.allocator,
        \\{"opencode-go":{"npm":"@ai-sdk/openai-compatible","models":{"same":{"limit":{"output":65536}}}}}
    );
    var official = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same\",\"protocol\":\"anthropic\"}]}", .opencode_go);
    defer official.deinit(t.allocator);
    defer listing.deinit(t.allocator);
    try m.mergeOfficial(t.allocator, &listing, &official, .opencode_go);
    var cache = try m.commit(&sandbox.root, m.bit(.opencode_go), listing);
    defer cache.deinit(t.allocator);
    const entry: catalog.Entry = .{ .provider = .opencode_go, .selector = "opencode-go/same", .model = .{ .name = "same", .context_tokens = 131072, .protocol = .chat } };
    try t.expect(m.outputFor(&cache, entry) == null);
    var config: cfg.Config = .{ .provider = catalog.connection(.opencode_go), .model = entry.model };
    m.applyOutput(&cache, &config);
    try t.expect(config.model.output_tokens == null);
}
test "output cache current schema rejects unbounded values transactionally" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var buffer: [1024]u8 = undefined;
    for ([_][]const u8{ "0", "1048577", "4294967296", "1.5", "\"100\"", "-1" }) |invalid_output| {
        const body = try std.fmt.bufPrint(&buffer, "{{\"version\":17,\"models\":[{{\"provider\":\"deepseek\",\"id\":\"same\",\"output_tokens\":{s}}}]}}", .{invalid_output});
        try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = m.file_name, .data = body });
        const before = try sandbox.root.dir.statFile(sandbox.root.io, m.file_name, .{});
        if (m.commit(&sandbox.root, 0, .{})) |value| {
            var unexpected = value;
            unexpected.deinit(t.allocator);
            return error.ExpectedInvalidCache;
        } else |_| {}
        try t.expectEqual(before.inode, (try sandbox.root.dir.statFile(sandbox.root.io, m.file_name, .{})).inode);
    }
}
test "public output invalid values unknown and no cross provider votes" {
    const body =
        \\{"opencode":{"npm":"@ai-sdk/openai","models":{"zero":{"limit":{"output":0}},"negative":{"limit":{"output":-1}},"float":{"limit":{"output":1.5}},"string":{"limit":{"output":"123"}},"overflow":{"limit":{"output":4294967296}},"large":{"limit":{"output":1048577}},"edge":{"limit":{"output":1048576}},"context":{"limit":{"context":65536},"budget_tokens":1000},"same":{},"unknown":{"provider":{"npm":"unsupported"},"limit":{"output":123}}}},"foreign":{"npm":"@ai-sdk/openai","models":{"same":{"limit":{"output":5000}}}}}
    ;
    var dev = try m.parseDev(t.allocator, body);
    defer dev.deinit(t.allocator);
    for (dev.directory.rows[0..dev.directory.count], 0..) |row, index| {
        if (std.mem.eql(u8, dev.directory.name(index), "edge")) {
            try t.expectEqual(@as(?u32, 1048576), row.dev_output_tokens);
        } else try t.expect(row.dev_output_tokens == null);
    }
}
test "dynamic metadata merges all three directories and exact adapters across cache reload" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var listing = try officialThree();
    defer listing.deinit(t.allocator);
    var cache = try m.commit(&sandbox.root, m.provider_mask, listing);
    defer cache.deinit(t.allocator);
    try t.expect(m.hasDirectory(&cache, .deepseek));
    try t.expect(m.hasDirectory(&cache, .opencode_go));
    try t.expect(m.hasDirectory(&cache, .opencode_zen));
    try t.expectEqual(.chat, m.findEntry(&cache, "deepseek/fresh-deepseek").?.model.protocol);
    try t.expectEqual(.auto, m.findEntry(&cache, "opencode-zen/fresh-native").?.model.protocol);
    try t.expect(m.findEntry(&cache, "opencode-zen/gpt-5.2") == null);
    var dev = try m.parseDev(t.allocator, public_catalog);
    defer dev.deinit(t.allocator);
    try m.mergeDev(t.allocator, &listing, &dev);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, m.provider_mask, listing);
    cache.deinit(t.allocator);
    cache = try m.load(&sandbox.root);
    try t.expectEqual(.anthropic, m.findEntry(&cache, "opencode-go/fresh-shared").?.model.protocol);
    try t.expectEqual(.chat, m.findEntry(&cache, "opencode-zen/fresh-shared").?.model.protocol);
    const native = m.findEntry(&cache, "opencode-zen/fresh-native").?;
    try t.expectEqual(.anthropic, native.model.protocol);
    try t.expectEqual(@as(?u32, 65536), m.capacityFor(&cache, native));
    const declaration = m.entryDeclaration(&cache, native).?;
    try t.expectEqual(.anthropic, declaration.format);
    try t.expectEqualStrings("disabled", declaration.map.off.?);
    try t.expectEqualStrings("high", declaration.map.high.?);
    var config: cfg.Config = .{ .provider = .{ .base_url = cfg.providers.Id.opencode_zen.baseUrl() }, .model = native.model };
    m.applyReasoning(&cache, &config);
    try t.expectEqual(.metadata, config.model.reasoning_source);
    config.model.reasoning_source = .explicit;
    config.model.reasoning = .{ .format = .anthropic, .map = .{ .high = "user-wire" } };
    m.applyReasoning(&cache, &config);
    try t.expectEqualStrings("user-wire", config.model.reasoning.?.map.high.?);
}
test "dynamic metadata source failures delisting and stale credentials never invent new entries" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var cache = try commitOwned(&sandbox.root, m.provider_mask, try officialThree());
    defer cache.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator, public_catalog));
    var stale = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"stale-id\",\"protocol\":\"responses\"}]}", .opencode_zen);
    defer stale.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, stale);
    try t.expect(cache.directory.find(.opencode_zen, "stale-id") == null);
    try t.expect(m.findEntry(&cache, "opencode-zen/fresh-native") != null);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, .{});
    try t.expectEqual(.anthropic, m.findEntry(&cache, "opencode-go/fresh-shared").?.model.protocol);
    var empty = try m.parseListing(t.allocator, "{\"data\":[]}", .opencode_zen);
    defer empty.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, m.bit(.opencode_zen), empty);
    try t.expect(m.findEntry(&cache, "opencode-zen/fresh-native") == null);
    try t.expect(m.restoreEntry(&cache, .opencode_zen, "fresh-native") != null);
    try t.expect(m.findEntry(&cache, "opencode-go/fresh-shared") != null);
    var reloaded = try m.load(&sandbox.root);
    defer reloaded.deinit(t.allocator);
    try t.expect(m.hasDirectory(&reloaded, .opencode_zen));
    try t.expect(m.findEntry(&reloaded, "opencode-zen/gpt-5.2") == null);
}
test "dynamic metadata official protocol wins while unknown adapter removes derived controls" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var official = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"fresh-native\",\"protocol\":\"chat\",\"effort\":{\"supported_levels\":[\"high\"]}}]}", .opencode_zen);
    defer official.deinit(t.allocator);
    var cache = try m.commit(&sandbox.root, m.bit(.opencode_zen), official);
    defer cache.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator, public_catalog));
    const entry = m.findEntry(&cache, "opencode-zen/fresh-native").?;
    try t.expectEqual(.chat, entry.model.protocol);
    try t.expect(m.entryDeclaration(&cache, entry) == null);
    var entry_owner = cache;
    cache = .{};
    defer entry_owner.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator,
        \\{"opencode":{"npm":"@ai-sdk/openai-compatible","models":{"fresh-native":{"reasoning_options":[{"type":"effort","values":["low"]}]}}}}
    ));
    const compatible = m.entryDeclaration(&cache, entry).?;
    try t.expectEqual(.standard, compatible.format);
    try t.expectEqualStrings("low", compatible.map.low.?);
    var unknown = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"fresh-native\"}]}", .opencode_zen);
    defer unknown.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, m.bit(.opencode_zen), unknown);
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator,
        \\{"opencode":{"npm":"unrecognized-adapter","models":{"fresh-native":{}}}}
    ));
    const pending = m.findEntry(&cache, "opencode-zen/fresh-native").?;
    try t.expectEqual(.auto, pending.model.protocol);
    try t.expect(m.entryDeclaration(&cache, pending) == null);
    try t.expectEqual(@as(u32, 32768), pending.model.context_tokens);
}
test "dynamic metadata source merges retain all rows beyond the former limit" {
    var target: m.Listing = .{ .dev_done = true };
    defer target.deinit(t.allocator);
    var name: [32]u8 = undefined;
    for (0..1536) |index| {
        _ = try target.directory.upsert(t.allocator, .opencode_go, try std.fmt.bufPrint(&name, "merge-{d}", .{index}));
    }
    var source: m.Listing = .{ .directory_mask = m.bit(.opencode_go), .dev_done = true };
    defer source.deinit(t.allocator);
    for ([_][]const u8{ "merge-0", "overflow-new" }) |id| {
        const row = try source.directory.upsert(t.allocator, .opencode_go, id);
        row.tokens = 222;
        row.dev_context_tokens = 888;
        row.dev_present = true;
    }
    try m.mergeOfficial(t.allocator, &target, &source, .opencode_go);
    try m.mergeDev(t.allocator, &target, &source);
    try t.expectEqual(@as(usize, 1537), target.directory.count);
    try t.expectEqual(@as(?u32, 222), target.directory.rows[target.directory.find(.opencode_go, "merge-0").?].tokens);
    try t.expectEqual(@as(?u32, 888), target.directory.rows[target.directory.find(.opencode_go, "overflow-new").?].dev_context_tokens);
}
test "official row fields survive public-only directory publication" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    // Cached declarations still require the only canonical wire spellings.
    for ([_][]const u8{
        "{\"version\":17,\"models\":[{\"provider\":\"opencode_zen\",\"id\":\"bad-level\",\"reasoning\":{\"map\":{\"high\":\"intensive\"}}}]}",
        "{\"version\":17,\"models\":[{\"provider\":\"opencode_zen\",\"id\":\"bad-off\",\"reasoning\":{\"map\":{\"off\":\"disabled\"}}}]}",
        "{\"version\":17,\"models\":[{\"provider\":\"deepseek\",\"id\":\"bad-off\",\"reasoning\":{\"format\":\"deepseek\",\"map\":{\"off\":\"none\"}}}]}",
    }) |invalid| {
        try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = m.file_name, .data = invalid });
        try t.expectError(error.InvalidMetadata, m.load(&sandbox.root));
    }
    const legacy = "{\"version\":17,\"models\":[{\"provider\":\"opencode_zen\",\"id\":\"gpt-5.2\",\"protocol\":\"responses\",\"context_window\":100000,\"available\":true,\"reasoning\":{\"map\":{\"high\":\"high\"}}}]}";
    try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = m.file_name, .data = legacy });
    var cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator,
        \\{"opencode":{"npm":"@ai-sdk/openai","models":{"gpt-5.2":{"reasoning_options":[{"type":"effort","values":["low"]}]}}}}
    ));
    defer cache.deinit(t.allocator);
    // Public reasoning is selected while the legacy official capacity and raw
    // official declaration remain intact in storage.
    try t.expect(!m.hasDirectory(&cache, .opencode_zen));
    const entry = m.findEntry(&cache, "opencode-zen/gpt-5.2").?;
    try t.expectEqual(@as(?u32, 100000), m.capacityFor(&cache, entry));
    const declaration = m.entryDeclaration(&cache, entry).?;
    try t.expectEqualStrings("low", declaration.map.low.?);
    try t.expect(declaration.map.high == null);
    try t.expectEqualStrings("high", cache.directory.rows[cache.directory.find(.opencode_zen, "gpt-5.2").?].reasoning.?.declaration().map.high.?);
    // Keep the cache alive while its entry's selector and model name are borrowed.
    var entry_owner = cache;
    cache = .{};
    defer entry_owner.deinit(t.allocator);
    // Conflicting public routing cannot authorize reasoning for the official route.
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator,
        \\{"opencode":{"npm":"@ai-sdk/openai-compatible","models":{"gpt-5.2":{"reasoning_options":[{"type":"effort","values":["low"]}]}}}}
    ));
    try t.expect(m.entryDeclaration(&cache, entry) == null);
    try t.expectEqualStrings("high", cache.directory.rows[cache.directory.find(.opencode_zen, "gpt-5.2").?].reasoning.?.declaration().map.high.?);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, .{});
    cache.deinit(t.allocator);
    cache = try m.load(&sandbox.root);
    try t.expect(!m.hasDirectory(&cache, .opencode_zen));
    try t.expectEqual(@as(?u32, 100000), m.capacityFor(&cache, entry));
    try t.expect(m.entryDeclaration(&cache, entry) == null);
    try t.expectEqualStrings("high", cache.directory.rows[cache.directory.find(.opencode_zen, "gpt-5.2").?].reasoning.?.declaration().map.high.?);
    // A later successful official refresh supersedes those old values, including
    // clearing omitted capacity/effort rather than reviving legacy metadata.
    var fresh = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"gpt-5.2\"}]}", .opencode_zen);
    defer fresh.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, m.bit(.opencode_zen), fresh);
    const updated = m.findEntry(&cache, "opencode-zen/gpt-5.2").?;
    try t.expect(m.hasDirectory(&cache, .opencode_zen));
    try t.expect(m.capacityFor(&cache, updated) == null);
    try t.expect(cache.directory.rows[cache.directory.find(.opencode_zen, "gpt-5.2").?].reasoning == null);
    try t.expectEqualStrings("low", m.entryDeclaration(&cache, updated).?.map.low.?);
}
test "context public exact SDK routes roundtrip official precedence and frozen entries" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var listing = try m.parseDev(t.allocator,
        \\{"deepseek":{"npm":"@ai-sdk/openai-compatible","models":{"same/raw":{"limit":{"context":131072,"output":4096}}}},"opencode-go":{"npm":"@ai-sdk/anthropic","models":{"same/raw":{"limit":{"context":262144}}}},"opencode":{"npm":"@ai-sdk/openai","models":{"same/raw":{"limit":{"context":524288}}}}}
    );
    defer listing.deinit(t.allocator);
    var official = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same/raw\",\"protocol\":\"chat\",\"context_window\":65536}]}", .deepseek);
    defer official.deinit(t.allocator);
    try m.mergeOfficial(t.allocator, &listing, &official, .deepseek);
    try t.expectEqual(@as(?u32, 131072), listing.directory.rows[0].dev_context_tokens);
    var cache = try m.commit(&sandbox.root, m.bit(.deepseek), listing);
    defer cache.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.load(&sandbox.root);
    for (legacyProviders) |id| {
        const entry = m.restoreEntry(&cache, id, "same/raw").?;
        const expected: u32 = switch (id) {
            .deepseek => 65536,
            .opencode_go => 262144,
            .opencode_zen => 524288,
            .openai_codex, .openai, .openrouter, .bailian => return error.UnexpectedFixtureProvider,
        };
        try t.expectEqual(@as(?u32, expected), m.contextFor(&cache, entry));
        try t.expectEqual(expected, entry.model.context_tokens);
        try t.expectEqual(if (id == .deepseek) @as(?u32, 65536) else null, m.capacityFor(&cache, entry));
        var mismatch = entry;
        mismatch.model.protocol = .auto;
        try t.expect(m.contextFor(&cache, mismatch) == null);
        mismatch.model.protocol = if (entry.model.protocol == .chat) .anthropic else .chat;
        try t.expect(m.contextFor(&cache, mismatch) == null);
        mismatch = entry;
        mismatch.model.name = "same";
        try t.expect(m.contextFor(&cache, mismatch) == null);
        mismatch.model.name = "SAME/raw";
        try t.expect(m.contextFor(&cache, mismatch) == null);
        mismatch.model.name = entry.selector; // selector is not the exact raw ID.
        try t.expect(m.contextFor(&cache, mismatch) == null);
    }
    const frozen = m.restoreEntry(&cache, .opencode_go, "same/raw").?;
    var frozen_owner = cache;
    cache = .{};
    defer frozen_owner.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, .{}); // Failure preserves both sources.
    try t.expectEqual(@as(?u32, 262144), m.contextFor(&cache, frozen));
    var replacement = try m.parseDev(t.allocator,
        \\{"opencode-go":{"npm":"@ai-sdk/anthropic","models":{"same/raw":{"limit":{"context":1048576}}}}}
    );
    defer replacement.deinit(t.allocator);
    try m.mergeDev(t.allocator, &listing, &replacement);
    try t.expect(listing.directory.rows[listing.directory.find(.opencode_zen, "same/raw").?].dev_context_tokens == null);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, 0, replacement);
    try t.expectEqual(@as(u32, 262144), frozen.model.context_tokens);
    try t.expectEqual(@as(u32, 1048576), m.restoreEntry(&cache, .opencode_go, "same/raw").?.model.context_tokens);
    try t.expectEqual(@as(?u32, 65536), m.contextFor(&cache, m.restoreEntry(&cache, .deepseek, "same/raw").?));
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator,
        \\{"opencode-go":{"npm":"@ai-sdk/anthropic","models":{"same/raw":{"limit":{"output":8192}}}}}
    ));
    try t.expect(m.contextFor(&cache, frozen) == null); // Omitted field clears context, not output.
    try t.expectEqual(@as(?u32, 8192), m.outputFor(&cache, frozen));
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator, "{}"));
    try t.expect(m.contextFor(&cache, frozen) == null); // Omitted model also clears it.
    try t.expect(m.outputFor(&cache, frozen) == null);
}
test "context official protocol conflicts block public fallback and public never impersonates official" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var listing = try m.parseDev(t.allocator,
        \\{"opencode-go":{"npm":"@ai-sdk/openai-compatible","models":{"same":{"limit":{"context":262144}}}}}
    );
    var official = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same\",\"protocol\":\"anthropic\"}]}", .opencode_go);
    defer official.deinit(t.allocator);
    defer listing.deinit(t.allocator);
    try m.mergeOfficial(t.allocator, &listing, &official, .opencode_go);
    var cache = try m.commit(&sandbox.root, m.bit(.opencode_go), listing);
    defer cache.deinit(t.allocator);
    var entry = m.restoreEntry(&cache, .opencode_go, "same").?;
    try t.expect(m.contextFor(&cache, entry) == null);
    entry.model.protocol = .chat;
    try t.expect(m.contextFor(&cache, entry) == null);
    entry.provider = .deepseek;
    try t.expect(m.contextFor(&cache, entry) == null);
    var unknown = try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same\"}]}", .opencode_go);
    defer unknown.deinit(t.allocator);
    cache.deinit(t.allocator);
    cache = try m.commit(&sandbox.root, m.bit(.opencode_go), unknown);
    entry = m.restoreEntry(&cache, .opencode_go, "same").?;
    try t.expectEqual(@as(?u32, 262144), m.contextFor(&cache, entry));
    try t.expectEqual(@as(u32, 262144), entry.model.context_tokens);
    try t.expect(m.capacityFor(&cache, entry) == null);
    const row = cache.directory.rows[cache.directory.find(.opencode_go, "same").?];
    try t.expect(row.tokens == null);
    try t.expectEqual(@as(?u32, 262144), row.dev_context_tokens);
    // Valid official window wins even when public routing disagrees.
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, m.bit(.opencode_go), try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"same\",\"protocol\":\"anthropic\",\"context_window\":65536}]}", .opencode_go));
    entry = m.restoreEntry(&cache, .opencode_go, "same").?;
    try t.expectEqual(@as(?u32, 65536), m.contextFor(&cache, entry));
}
test "context public only integer limit context bounds no peer inference or output coupling" {
    const body =
        \\{"opencode":{"npm":"@ai-sdk/openai","models":{"zero":{"limit":{"context":0}},"negative":{"limit":{"context":-1}},"float":{"limit":{"context":1.5}},"exponent":{"limit":{"context":1e5}},"string":{"limit":{"context":"123"}},"null":{"limit":{"context":null}},"bool":{"limit":{"context":true}},"object":{"limit":{"context":{}}},"array":{"limit":{"context":[]}},"overflow":{"limit":{"context":4294967296}},"large":{"limit":{"context":16777217}},"edge":{"limit":{"context":16777216,"output":8192}},"one":{"limit":{"context":1}},"wrong-field":{"context_window":100000,"limit":{"input":100000,"output":10000}},"bad-limit":{"limit":100000},"same":{},"unknown":{"provider":{"npm":"unsupported"},"limit":{"context":123}},"invalid":{"provider":{"npm":null},"limit":{"context":123}},"override":{"provider":{"npm":"@ai-sdk/anthropic"},"limit":{"context":65536}}}},"foreign":{"npm":"@ai-sdk/openai","models":{"same":{"limit":{"context":50000}}}}}
    ;
    var dev = try m.parseDev(t.allocator, body);
    defer dev.deinit(t.allocator);
    for (dev.directory.rows[0..dev.directory.count], 0..) |row, index| {
        const name = dev.directory.name(index);
        const expected: ?u32 = if (std.mem.eql(u8, name, "edge")) 16777216 else if (std.mem.eql(u8, name, "one")) 1 else if (std.mem.eql(u8, name, "override")) 65536 else null;
        try t.expectEqual(expected, row.dev_context_tokens);
        try t.expect(row.tokens == null);
    }
    const cache: m.Cache = .{ .directory = dev.directory };
    const edge = m.restoreEntry(&cache, .opencode_zen, "edge").?;
    try t.expectEqual(@as(?u32, 16777216), m.contextFor(&cache, edge));
    try t.expectEqual(@as(?u32, 8192), m.outputFor(&cache, edge));
    for ([_][]const u8{
        \\{"opencode":{"models":{"same":{"limit":{"context":1,"context":2}}}}}
        ,
        \\{"opencode":{"models":{"same":{"limit":{},"limit":{}}}}}
        ,
    }) |bad| try t.expectError(error.InvalidModelsDev, m.parseDev(t.allocator, bad));
}
test "context public replaces preset fallback but preserves compatible official window" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const legacy = "{\"version\":17,\"models\":[{\"provider\":\"opencode_zen\",\"id\":\"gpt-5.2\",\"protocol\":\"responses\",\"context_window\":100000,\"available\":true}]}";
    try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = m.file_name, .data = legacy });
    var public = try m.parseDev(t.allocator,
        \\{"opencode":{"npm":"@ai-sdk/openai","models":{"gpt-5.2":{"limit":{"context":262144}}}}}
    );
    defer public.deinit(t.allocator);
    var cache = try m.commit(&sandbox.root, 0, public);
    defer cache.deinit(t.allocator);
    var entry = m.restoreEntry(&cache, .opencode_zen, "gpt-5.2").?;
    try t.expectEqual(@as(?u32, 100000), m.contextFor(&cache, entry));
    try t.expectEqual(@as(u32, 100000), entry.model.context_tokens);
    var wrong = entry;
    wrong.model.protocol = .chat;
    try t.expect(m.contextFor(&cache, wrong) == null);
    // Official success without a window supersedes the old official value.
    cache.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, m.bit(.opencode_zen), try m.parseListing(t.allocator, "{\"data\":[{\"id\":\"gpt-5.2\"}]}", .opencode_zen));
    entry = m.restoreEntry(&cache, .opencode_zen, "gpt-5.2").?;
    try t.expectEqual(@as(?u32, 262144), m.contextFor(&cache, entry));
    try t.expectEqual(@as(u32, 262144), entry.model.context_tokens);
    try t.expect(m.capacityFor(&cache, entry) == null);
    var entry_owner = cache;
    cache = .{};
    defer entry_owner.deinit(t.allocator);
    cache = try commitOwned(&sandbox.root, 0, try m.parseDev(t.allocator, "{}"));
    try t.expect(m.contextFor(&cache, entry) == null);
    const preset = @import("provider_catalog.zig").find("opencode-zen/gpt-5.2").?;
    try t.expectEqual(preset.model.context_tokens, m.restoreEntry(&cache, .opencode_zen, "gpt-5.2").?.model.context_tokens);
}
test "context current invalid cache values and invalid commit roll back durable fields" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var buffer: [1024]u8 = undefined;
    for ([_][]const u8{ "0", "16777217", "4294967296", "1.5", "1e5", "\"100\"", "-1", "true", "{}", "[]" }) |invalid_context| {
        const body = try std.fmt.bufPrint(&buffer, "{{\"version\":17,\"models\":[{{\"provider\":\"deepseek\",\"id\":\"same\",\"dev_context_tokens\":{s}}}]}}", .{invalid_context});
        try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = m.file_name, .data = body });
        const before = try sandbox.root.dir.statFile(sandbox.root.io, m.file_name, .{});
        if (m.claim(&sandbox.root, m.dev_bit, false)) |value| {
            var unexpected = value;
            unexpected.cache.deinit(t.allocator);
            return error.ExpectedInvalidCache;
        } else |_| {}
        if (m.commit(&sandbox.root, 0, .{})) |value| {
            var unexpected = value;
            unexpected.deinit(t.allocator);
            return error.ExpectedInvalidCache;
        } else |_| {}
        try t.expectEqual(before.inode, (try sandbox.root.dir.statFile(sandbox.root.io, m.file_name, .{})).inode);
        const after = try sandbox.root.read(t.allocator, m.file_name, 0, 1024 * 1024);
        defer t.allocator.free(after.data);
        try t.expectEqualStrings(body, after.data);
    }
    try sandbox.root.dir.writeFile(sandbox.root.io, .{ .sub_path = m.file_name, .data = "{\"version\":17}" });
    var listing = try m.parseDev(t.allocator,
        \\{"deepseek":{"npm":"@ai-sdk/openai-compatible","models":{"same":{"limit":{"context":65536,"output":4096}}}}}
    );
    defer listing.deinit(t.allocator);
    var saved = try m.commit(&sandbox.root, 0, listing);
    defer saved.deinit(t.allocator);
    listing.directory.rows[0].dev_context_tokens = 16777217;
    listing.directory.rows[0].dev_output_tokens = 8192;
    try t.expectError(error.InvalidMetadata, m.commit(&sandbox.root, 0, listing));
    var after = try m.load(&sandbox.root);
    defer after.deinit(t.allocator);
    try expectLogicalCache(&saved, &after);
}
test "foreign profile cannot manufacture a preset across reload or empty listing" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var public = try m.parseDev(t.allocator,
        \\{"foreign":{"npm":"@ai-sdk/anthropic","models":{"claude-haiku-5-5":{"limit":{"context":1000000,"output":8192},"reasoning_options":[{"type":"toggle"},{"type":"effort","values":["high"]}]}}}}
    );
    defer public.deinit(t.allocator);
    var committed = try m.commitAt(&sandbox.root, 0, public, 1000);
    defer committed.deinit(t.allocator);
    var first = try m.load(&sandbox.root);
    defer first.deinit(t.allocator);
    const entry = m.restoreEntry(&first, .opencode_go, "claude-haiku-5-5").?;
    var empty = try m.parseListing(t.allocator, "{\"data\":[]}", .opencode_go);
    defer empty.deinit(t.allocator);
    var committed_empty = try m.commitAt(&sandbox.root, m.bit(.opencode_go), empty, 1100);
    defer committed_empty.deinit(t.allocator);
    var reloaded = try m.load(&sandbox.root);
    defer reloaded.deinit(t.allocator);
    try t.expect(reloaded.directory.find(.opencode_go, "claude-haiku-5-5") == null);
    try t.expect(m.hasDirectory(&reloaded, .opencode_go));
    try t.expect(m.entryDeclaration(&reloaded, entry) == null);
    try t.expect(m.dynamicEntry(&reloaded, .opencode_go, "claude-haiku-5-5") == null);
    try t.expect(m.contextFor(&reloaded, entry) == null);
    try t.expect(m.outputFor(&reloaded, entry) == null);
}
