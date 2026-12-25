//! Explicit built-in service identities and exact endpoints.
//! Credentials belong to declared registry connections, never service slots.
const std = @import("std");

pub const Id = enum {
    deepseek,
    opencode_zen,
    opencode_go,
    openai_codex,
    openai,
    openrouter,
    bailian,

    pub const all = [_]Id{ .deepseek, .opencode_zen, .opencode_go, .openai_codex, .openai, .openrouter, .bailian };

    pub fn label(self: Id) []const u8 {
        return switch (self) {
            .deepseek => "DeepSeek",
            .opencode_zen => "OpenCode Zen",
            .opencode_go => "OpenCode Go",
            .openai_codex => "OpenAI Codex/ChatGPT",
            .openai => "OpenAI API",
            .openrouter => "OpenRouter",
            .bailian => "Alibaba Cloud Bailian",
        };
    }
    pub fn slug(self: Id) []const u8 {
        return switch (self) {
            .deepseek => "deepseek",
            .opencode_zen => "opencode-zen",
            .opencode_go => "opencode-go",
            .openai_codex => "openai-codex",
            .openai => "openai",
            .openrouter => "openrouter",
            .bailian => "bailian",
        };
    }
    pub fn baseUrl(self: Id) []const u8 {
        return switch (self) {
            .deepseek => "https://api.deepseek.com",
            .opencode_zen => "https://opencode.ai/zen/v1",
            .opencode_go => "https://opencode.ai/zen/go/v1",
            .openai_codex => "https://chatgpt.com/backend-api/codex",
            .openai => "https://api.openai.com/v1",
            .openrouter => "https://openrouter.ai/api/v1",
            .bailian => "https://dashscope.aliyuncs.com/compatible-mode/v1",
        };
    }
    pub fn fromUrl(url: []const u8) ?Id {
        const normalized = std.mem.trimEnd(u8, url, "/");
        for (all) |id| if (std.mem.eql(u8, normalized, id.baseUrl())) return id;
        if (std.mem.eql(u8, normalized, "https://api.deepseek.com/v1")) return .deepseek;
        if (std.mem.eql(u8, normalized, "https://opencode.ai/inference/go/v1")) return .opencode_go;
        if (std.mem.eql(u8, normalized, "https://opencode.ai/inference/v1")) return .opencode_zen;
        return null;
    }
    pub fn fromSlug(value: []const u8) ?Id {
        for (all) |id| if (std.mem.eql(u8, value, id.slug())) return id;
        return null;
    }
    pub fn usesSessionHeader(self: Id) bool {
        return self == .opencode_zen or self == .opencode_go;
    }
};
