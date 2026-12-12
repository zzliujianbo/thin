//! Keep yellow headings, blue links, purple inline/bullets and green code.
//! Use the 256-color cube for vivid yellow/green and a cooler violet, avoiding
//! the gray/red cast of theme-defined bright slots. Blue stays at slot 12.
//! Composer occupancy colors the basename with a single interpolated RGB tone;
//! the selected approval choice uses terminal inverse. Only our renderer emits SGR;
//! model/user bytes are sanitized separately, never interpreted as escapes.
const std = @import("std");
const activity = @import("../presentation/activity.zig");

pub const reset = "\x1b[0m";
/// Terminal inverse for the selected approval choice: a block with the
/// terminal's own foreground/background, so it follows light and dark themes.
pub const reverse = "\x1b[7m";
pub const accent = "\x1b[38;5;208m";
pub const progress_unknown = "\x1b[39m"; // Terminal-default text; unknown is not 0%.

pub fn progressTone(permille: u128) [3]u8 {
    return occupancy(.dark, permille);
}

pub fn occupancy(mode: Mode, permille: u128) [3]u8 {
    const p: u32 = @intCast(@min(permille, 1000));
    const base: [3]u32 = if (mode == .light) .{ 40, 48, 55 } else .{ 255, 255, 255 };
    const orange: [3]u32 = if (mode == .light) .{ 163, 76, 0 } else .{ 255, 135, 0 };
    const red: [3]u32 = if (mode == .light) .{ 174, 22, 39 } else .{ 255, 48, 48 };
    const from = if (p <= 500) base else orange;
    const to = if (p <= 500) orange else red;
    const t = if (p <= 500) p else p - 500;
    var rgb: [3]u8 = undefined;
    for (from, to, &rgb) |lo, hi, *channel| channel.* = @intCast((lo * (500 - t) + hi * t + 250) / 500);
    return rgb;
}
pub const heading = "\x1b[1m\x1b[38;5;220m";
/// Bold terminal-default foreground, readable on light and dark themes.
pub const strong = "\x1b[1m";
pub const muted = "\x1b[38;5;245m";
/// Low-saturation gray-blue Thinking, plain and quieter than answer accents.
pub const thinking = "\x1b[38;5;103m";
/// The first live line of plain prose is brighter than the reasoning it replaces.
pub const live_text = "\x1b[38;5;117m";
pub const md_dim = "\x1b[39m\x1b[2m";
pub const quote = md_dim ++ "\x1b[3m";
pub const link = "\x1b[4m\x1b[38;5;12m";
/// Foreground only, even for fenced/indented code; no row background or padding.
pub const inline_code = "\x1b[38;5;141m";
pub const command = inline_code;
pub const code = "\x1b[38;5;77m";
pub const table_header = "\x1b[1m";
pub const bullet = inline_code;
/// File-change counts are independent of Markdown brightness.
pub const diff_added = "\x1b[38;5;2m";
pub const diff_removed = "\x1b[38;5;1m";
pub const user = "\x1b[38;5;255m\x1b[48;2;52;36;24m";
pub const user_background = "\x1b[48;2;52;36;24m";

pub const success = "\x1b[38;5;114m";
/// Tool names stay distinct from both the status slot (success/failure/pulse)
/// and the command summary (muted/failure/caution).
pub const tool_name = "\x1b[38;5;75m";
/// Stable digit badges for successive hundreds, independent of activity clocks.
pub const tool_hundreds = [_][]const u8{ tool_name, inline_code, "\x1b[38;5;37m", "\x1b[38;5;175m" };
/// Row timing stays readable next to muted labels without competing with the
/// outcome colour: a dim teal, not a second highlight.
pub const duration = "\x1b[38;5;66m";
pub const warning = "\x1b[38;5;220m";
pub const failure = "\x1b[38;5;203m";
pub const caution = "\x1b[38;5;214m";
pub const approval_allow = "\x1b[30;48;5;208m";
/// Foreground only: the editor/background remain the terminal's defaults.
pub const model_flow = [_][]const u8{
    "\x1b[38;5;242m", "\x1b[38;5;246m", "\x1b[38;5;250m", "\x1b[38;5;255m",
    "\x1b[38;5;223m", "\x1b[38;5;215m", "\x1b[38;5;214m", "\x1b[38;5;208m",
    "\x1b[38;5;173m", "\x1b[38;5;137m", "\x1b[38;5;245m", "\x1b[38;5;243m",
};
pub const model_slow = [_][]const u8{
    "\x1b[38;5;167m", "\x1b[38;5;203m", "\x1b[38;5;204m", "\x1b[38;5;210m",
    "\x1b[38;5;217m", "\x1b[38;5;216m", "\x1b[38;5;209m", "\x1b[38;5;203m",
    "\x1b[38;5;198m", "\x1b[38;5;197m", "\x1b[38;5;196m", "\x1b[38;5;161m",
};
pub const model_fast = [_][]const u8{
    "\x1b[38;5;65m",  "\x1b[38;5;71m",  "\x1b[38;5;77m",  "\x1b[38;5;83m",
    "\x1b[38;5;119m", "\x1b[38;5;155m", "\x1b[38;5;194m", "\x1b[38;5;157m",
    "\x1b[38;5;120m", "\x1b[38;5;84m",  "\x1b[38;5;78m",  "\x1b[38;5;72m",
};

pub fn modelPalette(band: activity.RateBand) []const []const u8 {
    return switch (band) {
        .unknown, .standard => &model_flow,
        .slow => &model_slow,
        .fast => &model_fast,
    };
}

/// A configured request level. This does not claim provider-internal depth.
pub fn effortColor(effort: activity.ReasoningEffort) []const u8 {
    return switch (effort) {
        .unspecified, .unknown => reset,
        .off => muted,
        .minimal => "\x1b[38;5;117m",
        .low => success,
        .medium => reset,
        .high => "\x1b[38;5;75m",
        .xhigh => "\x1b[38;5;171m",
        .max => "\x1b[38;5;177m", // Distinct brighter violet for maximum effort.
    };
}

/// Composer busy marker only; no blink/background or idle animation.
pub const command_pulse = [_][]const u8{
    "\x1b[38;5;173m", "\x1b[38;5;208m", "\x1b[38;5;214m", "\x1b[38;5;220m",
    "\x1b[38;5;223m", "\x1b[38;5;220m", "\x1b[38;5;214m", "\x1b[38;5;208m",
};

/// An executing command is lit by one 15-cell band that bounces across it: the
/// column at the head is brightest and the band fades behind it, then the head
/// reverses at the edge. The status slot and tool name stay outside this sweep.
/// Foreground-only warm 256-color levels (no truecolor, no background, no bold),
/// so a cluster, its column and its cell width never move and no glyph is
/// swapped frame to frame; the row is muted where the band is not.
pub const flow_band = [_][]const u8{
    "\x1b[38;5;223m", "\x1b[38;5;222m", "\x1b[38;5;221m",
    "\x1b[38;5;220m", "\x1b[38;5;214m", "\x1b[38;5;209m",
    "\x1b[38;5;208m", "\x1b[38;5;203m", "\x1b[38;5;202m",
    "\x1b[38;5;197m", "\x1b[38;5;196m", "\x1b[38;5;173m",
    "\x1b[38;5;137m", "\x1b[38;5;130m", "\x1b[38;5;94m",
};

/// Local display preference. The worker and cached Markdown always use the
/// canonical palette. Adapt only the final, sanitized terminal frame, after
/// tail comparison and before any partial write. Keeping SGR lengths fixed
/// preserves every recorded delivery, resize and cursor offset.
pub const Mode = enum {
    dark,
    light,

    pub fn parse(value: ?[]const u8) Mode {
        return if (std.ascii.eqlIgnoreCase(value orelse "", "light")) .light else .dark;
    }
};

fn lightIndex(index: u8) u8 {
    return switch (index) {
        208, 209, 202 => 166, // brand and selection
        245, 243, 242 => 240,
        103 => 60, // reasoning
        117 => 30, // live prose
        75 => 25, // tool
        66, 37 => 23,
        141, 171, 175, 177 => 91, // commands and code spans
        77, 114, 71, 83, 119, 155, 194, 157, 120 => 28,
        220, 214, 221, 222 => 130,
        223, 215, 173, 137 => 94,
        203, 167, 204, 210, 217, 216, 198, 197, 196, 161 => 124,
        250, 255 => 235,
        else => index,
    };
}

pub fn applyLight(frame: []u8) void {
    const fg = "\x1b[38;5;";
    const background = "\x1b[48;5;00000230m";
    comptime std.debug.assert(background.len == user_background.len);
    var offset: usize = 0;
    while (std.mem.findScalarPos(u8, frame, offset, '\x1b')) |start| {
        offset = start + 1;
        const rest = frame[start..];
        if (std.mem.startsWith(u8, rest, user_background)) {
            @memcpy(rest[0..background.len], background);
            continue;
        }
        if (!std.mem.startsWith(u8, rest, fg)) continue;
        const number = rest[fg.len..];
        var n: usize = 0;
        while (n < @min(3, number.len) and std.ascii.isDigit(number[n])) n += 1;
        if (n < 2 or n >= number.len or number[n] != 'm') continue;
        const index = std.fmt.parseInt(u8, number[0..n], 10) catch continue;
        const color = lightIndex(index);
        if (color == index) continue;
        if (n == 3) number[0] = '0' + color / 100;
        number[n - 2] = '0' + color / 10 % 10;
        number[n - 1] = '0' + color % 10;
    }
}
