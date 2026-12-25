test "provider services have distinct exact endpoints" {
    const t = std.testing;
    for (Id.all) |id| {
        try t.expectEqual(id, Id.fromUrl(id.baseUrl()).?);
        try t.expectEqual(id, Id.fromSlug(id.slug()).?);
    }
    try t.expect(Id.fromUrl("https://opencode.ai.example/zen/v1") == null);
    try t.expect(Id.fromUrl("https://opencode.ai/zen/go/v1?key=foo") == null);
    try t.expect(Id.fromUrl("https://opencode.ai/zen/go/v10") == null);
    try t.expectEqual(Id.openai, Id.fromUrl("https://api.openai.com/v1/").?);
    try t.expect(Id.fromUrl("https://api.openai.com.example/v1") == null);
    try t.expect(!Id.openai.usesSessionHeader());
    try t.expectEqual(Id.openrouter, Id.fromUrl("https://openrouter.ai/api/v1/").?);
    try t.expect(Id.fromUrl("https://openrouter.ai.example/api/v1") == null);
    try t.expect(!Id.openrouter.usesSessionHeader());
    try t.expectEqual(Id.bailian, Id.fromUrl("https://dashscope.aliyuncs.com/compatible-mode/v1/").?);
    try t.expect(Id.fromUrl("https://dashscope.aliyuncs.com.example/compatible-mode/v1") == null);
    try t.expect(Id.fromUrl("https://dashscope.aliyuncs.com/api/v1") == null);
    try t.expect(Id.fromUrl("https://dashscope-intl.aliyuncs.com/compatible-mode/v1") == null);
    try t.expect(!Id.bailian.usesSessionHeader());
    try t.expectEqual(Id.deepseek, Id.fromUrl("https://api.deepseek.com/v1/").?);
    try t.expectEqual(Id.opencode_go, Id.fromUrl("https://opencode.ai/inference/go/v1/").?);
    try t.expectEqual(Id.opencode_zen, Id.fromUrl("https://opencode.ai/inference/v1").?);
    try t.expect(Id.fromUrl("https://opencode.ai/inference/go/v10") == null);
}

test "Bailian workspace accepts one ID or an empty public selection" {
    const t = std.testing;
    const public = try BailianWorkspace.parse("");
    try t.expectEqualStrings(Id.bailian.baseUrl(), try public.baseUrl(t.allocator));
    const workspace = try BailianWorkspace.parse("LLM-abc123");
    const url = try workspace.baseUrl(t.allocator);
    defer t.allocator.free(url);
    try t.expectEqualStrings("https://llm-abc123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", url);
    try t.expectEqualDeep(workspace, BailianWorkspace.fromUrl(url).?);
    for ([_][]const u8{ "-bad", "bad-", "a.b", "ws/x", "ws@host", "ws:443", "ws?", "a b", "trial", "sk-secret", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" }) |bad| {
        try t.expectError(error.InvalidInput, BailianWorkspace.parse(bad));
    }
    try t.expect(BailianWorkspace.fromUrl("https://u@host.cn-beijing.maas.aliyuncs.com/compatible-mode/v1") == null);
    try t.expect(BailianWorkspace.fromUrl("https://x.cn-beijing.maas.aliyuncs.com.example/compatible-mode/v1") == null);
}
