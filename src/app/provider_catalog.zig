//! Small local preset list, not live model discovery or an availability claim.
//! IDs, endpoints and windows were checked against the
//! public Pi 1.2.0 pi-ai providers/data/{deepseek,opencode,opencode-go}.json.
//! Go IDs/protocols follow the official endpoint table at opencode.ai/docs/go.
//! Newly added capacities are conservative LOCAL defaults, not official limits.
//! Official /models refresh controls availability of these verified mappings.
//! Never infer a model's protocol or thinking controls from its name.
const std = @import("std");
const cfg = @import("../core/config.zig");
pub const Id = cfg.providers.Id;

pub const Entry = struct {
    provider: Id,
    selector: []const u8,
    model: cfg.Model,
};
const minimax: cfg.Model = .{ .name = "minimax-m2.7", .context_tokens = 204800, .protocol = .chat };
const luna: cfg.Model = .{ .name = "gpt-5.6-luna", .context_tokens = 1050000, .protocol = .responses };

fn go(comptime name: []const u8, protocol: @import("../core/protocol.zig").Protocol) Entry {
    return .{ .provider = .opencode_go, .selector = "opencode-go/" ++ name, .model = .{ .name = name, .context_tokens = 32768, .protocol = protocol } };
}

// Exact text Responses routes/windows from pi-ai 1.6.0 providers/data/openai.json.
// The OpenAI ID listing also includes embeddings, audio and other endpoints;
// an unfamiliar ID alone is not evidence of an agent-compatible route.
fn openai(comptime name: []const u8, context: u32) Entry {
    return .{ .provider = .openai, .selector = "openai/" ++ name, .model = .{ .name = name, .context_tokens = context, .protocol = .responses } };
}

pub fn openaiText(name: []const u8) bool {
    for (entries) |entry| if (entry.provider == .openai and std.mem.eql(u8, entry.model.name, name)) return true;
    return false;
}

// Beijing Chat routes with Function Calling. The compatible /models response
// lists other modalities too and does not establish protocol or token limits.
// https://help.aliyun.com/zh/model-studio/text-generation-model
// https://help.aliyun.com/zh/model-studio/qwen-function-calling
fn bailian(comptime name: []const u8, context: u32) Entry {
    return .{ .provider = .bailian, .selector = "bailian/" ++ name, .model = .{ .name = name, .context_tokens = context, .protocol = .chat } };
}

pub const entries = [_]Entry{
    .{ .provider = .deepseek, .selector = "deepseek/deepseek-flash", .model = .{ .name = "deepseek-flash", .context_tokens = 1000000, .protocol = .chat } },
    .{ .provider = .deepseek, .selector = "deepseek/deepseek-v4-pro", .model = .{ .name = "deepseek-v4-pro", .context_tokens = 1000000, .protocol = .chat } },
    .{ .provider = .opencode_zen, .selector = "opencode-zen/minimax-m2.7", .model = minimax },
    .{ .provider = .opencode_zen, .selector = "opencode-zen/gpt-5.2", .model = .{ .name = "gpt-5.2", .context_tokens = 400000, .protocol = .responses } },
    .{ .provider = .opencode_zen, .selector = "opencode-zen/gpt-5.6-luna", .model = luna },
    .{ .provider = .opencode_go, .selector = "opencode-go/minimax-m2.7", .model = .{ .name = "minimax-m2.7", .context_tokens = 204800, .protocol = .anthropic } },
    .{ .provider = .opencode_go, .selector = "opencode-go/gpt-5.6-luna", .model = luna },
    go("claude-haiku-5-5", .anthropic),
    go("grok-4.7", .responses),
    go("grok-4.6", .responses),
    go("gpt-6-luna", .responses),
    go("glm-5.3-flash", .chat),
    go("glm-5.3", .chat),
    go("glm-5.2", .chat),
    go("kimi-k3", .chat),
    go("kimi-k2.7-code", .chat),
    go("kimi-k2.6", .chat),
    go("longcat-2.0", .chat),
    go("deepseek-v4.1-flash", .chat),
    go("deepseek-v4-pro", .chat),
    go("deepseek-v4-flash", .chat),
    go("deepseek-v4-flash-vision-exp", .chat),
    go("mimo-v2.6-flash", .chat),
    go("mimo-v2.6-pro", .chat),
    go("mimo-v2.5", .chat),
    go("mimo-v2.5-pro", .chat),
    go("minimax-m3", .anthropic),
    go("muse-spark-1.3-contributor", .responses),
    go("muse-spark-1.2-contributor", .responses),
    go("qwen3.8-max", .anthropic),
    go("qwen3.8-flash", .anthropic),
    go("qwen3.7-plus", .anthropic),
    go("hy4-preview", .chat),
    go("hy3", .chat),
    go("space-bunny", .chat),
    go("longcat-2.5-preview-free", .chat),
    go("step-5-preview-free", .chat),
    go("cat-jam-free", .chat),
    // Offline starting point; OpenRouter's public catalog supplies live availability.
    .{ .provider = .openrouter, .selector = "openrouter/openai/gpt-4o-mini", .model = .{ .name = "openai/gpt-4o-mini", .protocol = .chat, .context_tokens = 128000 } },
    bailian("qwen-plus", 1000000),
    bailian("qwen-flash", 1000000),
    bailian("qwen-max", 32768),
    bailian("qwen3-coder-flash", 1000000),
    bailian("qwen4-max", 1000000),
    bailian("qwen4-35b-a3b", 1000000),
    bailian("qwen3.8-max", 1000000),
    bailian("qwen3.8-flash", 1000000),
    bailian("qwen3.7-max", 1000000),
    bailian("qwen3.7-plus", 1000000),
    bailian("qwen3.7-flash", 1000000),
    bailian("qwen3.6-plus", 1000000),
    bailian("qwen3.6-flash", 1000000),
    bailian("qwen3.5-plus", 1000000),
    bailian("qwen3.5-flash", 1000000),
    openai("gpt-4o", 128000),
    openai("gpt-4o-mini", 128000),
    openai("gpt-4.1", 1047576),
    openai("gpt-4.1-mini", 1047576),
    openai("gpt-4.1-nano", 1047576),
    openai("o3", 200000),
    openai("o4-mini", 200000),
    openai("gpt-5", 400000),
    openai("gpt-5-mini", 400000),
    openai("gpt-5-nano", 400000),
    openai("gpt-5.1", 400000),
    openai("gpt-5.2", 400000),
    openai("gpt-5.4", 272000),
    openai("gpt-5.4-mini", 400000),
    openai("gpt-5.5", 272000),
    openai("gpt-6-luna", 272000),
    openai("chat-latest", 400000),
    openai("gpt-4", 8192),
    openai("gpt-4-turbo", 128000),
    openai("gpt-4o-2024-05-13", 128000),
    openai("gpt-4o-2024-08-06", 128000),
    openai("gpt-4o-2024-11-20", 128000),
    openai("gpt-5-chat-latest", 128000),
    openai("gpt-5-pro", 400000),
    openai("gpt-5.2-pro", 400000),
    openai("gpt-5.3-codex", 400000),
    openai("gpt-5.3-codex-spark", 128000),
    openai("gpt-5.4-nano", 400000),
    openai("gpt-5.4-pro", 1050000),
    openai("gpt-5.5-pro", 1050000),
    openai("gpt-5.6-cyber", 400000),
    openai("gpt-5.6-luna", 272000),
    openai("gpt-5.6-sol", 272000),
    openai("gpt-5.6-terra", 272000),
    openai("gpt-6-astra", 272000),
    openai("gpt-6-cyber", 1050000),
    openai("gpt-6-sol", 272000),
    openai("gpt-6.1-sol", 272000),
    openai("gpt-6.1-terra", 272000),
    openai("gpt-6.2-astra", 272000),
    openai("gpt-6.2-sol", 272000),
    openai("gpt-daybreak-blue-latest", 1050000),
    openai("gpt-daybreak-red-latest", 400000),
    openai("o1", 200000),
    openai("o1-pro", 200000),
    openai("o3-mini", 200000),
    openai("o3-pro", 200000),
};

pub fn connection(id: Id) cfg.Provider {
    return .{ .kind = id, .base_url = id.baseUrl(), .api_key_env = switch (id) {
        .openai => "OPENAI_API_KEY",
        .openrouter => "OPENROUTER_API_KEY",
        .bailian => "DASHSCOPE_API_KEY",
        else => "",
    }, .chat_max_tokens = true };
}
pub fn find(selector: []const u8) ?Entry {
    for (entries) |entry| if (std.mem.eql(u8, selector, entry.selector)) return entry;
    return null;
}
