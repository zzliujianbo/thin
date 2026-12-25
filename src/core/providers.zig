//! Explicit built-in service identities and exact endpoints.
//! Credentials belong to declared registry connections, never service slots.
const std = @import("std");

/// One DNS label, never a host or an arbitrary URL. Copies are self-contained
/// so a queued login or refresh cannot borrow mutable UI/config storage.
pub const BailianWorkspace = struct {
    bytes: [63]u8 = @splat(0),
    len: u8 = 0,

    pub const host_suffix = ".cn-beijing.maas.aliyuncs.com";
    const suffix = host_suffix ++ "/compatible-mode/v1";

    pub fn parse(value: []const u8) !BailianWorkspace {
        if (value.len == 0) return .{};
        if (value.len > 63 or value[0] == '-' or value[value.len - 1] == '-' or
            std.ascii.startsWithIgnoreCase(value, "sk-") or std.ascii.eqlIgnoreCase(value, "trial")) return error.InvalidInput;
        for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidInput;
        var result: BailianWorkspace = .{ .len = @intCast(value.len) };
        _ = std.ascii.lowerString(&result.bytes, value);
        return result;
    }

    pub fn id(self: *const BailianWorkspace) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn baseUrl(self: *const BailianWorkspace, a: std.mem.Allocator) ![]const u8 {
        if (self.len == 0) return Id.bailian.baseUrl();
        return std.fmt.allocPrint(a, "https://{s}" ++ suffix, .{self.id()});
    }

    pub fn fromUrl(url: []const u8) ?BailianWorkspace {
        const base = std.mem.trimEnd(u8, url, "/");
        if (std.mem.eql(u8, base, Id.bailian.baseUrl())) return .{};
        const rest = std.mem.cutPrefix(u8, base, "https://") orelse return null;
        const label = std.mem.cutSuffix(u8, rest, suffix) orelse return null;
        if (label.len == 0) return null;
        return parse(label) catch null;
    }
};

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
