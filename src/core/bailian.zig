//! Exact Beijing Chat routes. Limits here are conservative local defaults.
//! A listing controls membership, not which thinking parameters a route accepts.
//! https://help.aliyun.com/zh/model-studio/qwen-function-calling
//! https://help.aliyun.com/zh/model-studio/qwen-api-via-openai-chat-completions
//! https://help.aliyun.com/zh/model-studio/deep-thinking
const std = @import("std");
const thinking = @import("thinking.zig");

pub const Control = enum {
    fixed,
    qwen4,
    qwen38,
    qwen38_always,
    budget,
    budget_always,
    toggle,
    high_max,
    hybrid,
    kimi_pro,
    always,
    max_only,
    minimax,
    minimax_toggle,

    pub fn declaration(self: Control) ?thinking.Declaration {
        // Expose distinct effective levels only. Aliases such as Qwen4
        // "medium" and "high" select the same upstream setting.
        const map: thinking.LevelMap = switch (self) {
            .fixed => return null,
            .qwen4 => .{ .off = "none", .low = "low", .high = "high", .xhigh = "xhigh" },
            .qwen38, .qwen38_always => .{ .off = if (self == .qwen38) "none" else null, .low = "low", .medium = "medium", .xhigh = "xhigh" },
            .budget, .budget_always => .{ .off = if (self == .budget) "off" else null, .low = "4096", .medium = "8192", .high = "16384", .max = "on" },
            .toggle, .minimax_toggle => .{ .off = "off", .high = "on" },
            .high_max => .{ .off = "off", .high = "high", .max = "max" },
            .hybrid, .always => .{ .off = if (self == .hybrid) "off" else null, .low = "low", .high = "high", .max = "max" },
            .kimi_pro => .{ .off = "off", .low = "low", .medium = "medium", .high = "high", .max = "max" },
            .max_only => .{ .max = "max" },
            .minimax => .{ .low = "low", .medium = "medium", .high = "high", .xhigh = "xhigh", .max = "max" },
        };
        return .{ .format = switch (self) {
            .budget, .budget_always, .toggle, .minimax_toggle, .high_max, .hybrid, .kimi_pro => .bailian,
            else => .standard,
        }, .map = map };
    }
};

pub const Profile = struct {
    name: []const u8,
    context: u32,
    control: Control,
    tool_stream: bool = false,
};

fn route(name: []const u8, context: u32, control: Control) Profile {
    return .{ .name = name, .context = context, .control = control };
}
fn glm(name: []const u8, context: u32, control: Control) Profile {
    return .{ .name = name, .context = context, .control = control, .tool_stream = true };
}

pub const profiles = [_]Profile{
    route("qwen-plus", 1000000, .budget),
    route("qwen-flash", 1000000, .budget),
    route("qwen-max", 32768, .fixed),
    route("qwen3-coder-flash", 1000000, .fixed),
    route("qwen3-coder-plus", 1000000, .fixed),
    route("qwen4-max", 1000000, .qwen4),
    route("qwen4-35b-a3b", 1000000, .qwen4),
    route("qwen3.8-max", 1000000, .qwen38),
    route("qwen3.8-max-0902", 1000000, .qwen38),
    route("qwen3.8-flash", 1000000, .qwen38),
    route("qwen3.8-27b", 262144, .qwen38),
    route("qwen3.8-2.4t-a95b", 262144, .qwen38_always),
    route("qwen3.7-max", 1000000, .budget),
    route("qwen3.7-plus", 1000000, .budget),
    route("qwen3.7-flash", 1000000, .budget),
    route("qwen3.6-plus", 1000000, .budget),
    route("qwen3.6-flash", 1000000, .qwen38),
    route("qwen3.5-plus", 1000000, .budget),
    route("qwen3.5-flash", 1000000, .budget),
    route("qwen-plus-latest", 131072, .budget),
    route("qwen3-max", 262144, .fixed),
    route("qwen3.6-35b-a3b", 262144, .budget),
    route("qwen3.5-397b-a17b", 262144, .budget),
    route("qwen3.5-122b-a10b", 262144, .budget),
    route("qwen3.5-27b", 262144, .budget),
    route("qwen3.5-35b-a3b", 262144, .budget),
    route("deepseek-v4-pro", 1000000, .high_max),
    route("deepseek-v4-pro-0813", 1000000, .hybrid),
    route("deepseek-v4-flash-0731", 1000000, .hybrid),
    route("deepseek-v4.1-flash", 1000000, .hybrid),
    route("deepseek-v4.1-flash-1017", 1000000, .hybrid),
    route("deepseek-v4.1-flash-1214", 1000000, .hybrid),
    route("siliconflow/deepseek-v3.2", 128000, .toggle),
    route("siliconflow/deepseek-v3.1-terminus", 128000, .toggle),
    route("siliconflow/deepseek-r1-0528", 64000, .fixed),
    route("siliconflow/deepseek-v3-0324", 64000, .fixed),
    route("vanchin/deepseek-v3.2-think", 128000, .toggle),
    route("vanchin/deepseek-v3.1-terminus", 128000, .toggle),
    route("vanchin/deepseek-r1", 64000, .fixed),
    route("vanchin/deepseek-v3", 64000, .fixed),
    route("glm-5.4", 1000000, .always),
    route("glm-5.3", 1000000, .always),
    glm("glm-5.2", 200000, .high_max),
    glm("glm-5.1", 200000, .high_max),
    glm("glm-5", 200000, .high_max),
    route("kimi-k3.1-pro", 1000000, .kimi_pro),
    route("kimi-k3", 1000000, .hybrid),
    route("kimi-k2.7-code", 256000, .budget_always),
    route("kimi-k2.6", 256000, .budget),
    route("kimi-k2.5", 256000, .budget),
    route("kimi/kimi-k3.1-pro", 1000000, .max_only),
    route("kimi/kimi-k3.1-pro-highspeed", 1000000, .max_only),
    route("kimi/kimi-k3", 1000000, .max_only),
    route("kimi/kimi-k2.7-code-highspeed", 256000, .fixed),
    route("kimi/kimi-k2.7-code", 256000, .fixed),
    route("kimi/kimi-k2.6", 256000, .toggle),
    route("kimi/kimi-k2.5", 256000, .toggle),
    route("MiniMax-M2.5", 196608, .fixed),
    route("MiniMax/MiniMax-M4", 1000000, .minimax),
    route("MiniMax/MiniMax-M3.1-Flash", 1000000, .minimax),
    route("MiniMax/MiniMax-M3", 1000000, .minimax_toggle),
    route("MiniMax/MiniMax-M2.7", 196608, .fixed),
    route("MiniMax/MiniMax-M2.5", 196608, .fixed),
    route("MiniMax/MiniMax-M2.1", 196608, .fixed),
    route("antdigital/Ling-3.1-flash", 32768, .fixed),
    route("antdigital/ling-3.2-air", 32768, .fixed),
    route("Xing/Xing4.1-Preview", 32768, .fixed),
    route("mimo-v2.6-pro-ultraspeed", 1000000, .fixed),
    route("step-5-preview", 1000000, .fixed),
};

pub fn find(name: []const u8) ?Profile {
    for (profiles) |profile| if (std.mem.eql(u8, profile.name, name)) return profile;
    return null;
}
