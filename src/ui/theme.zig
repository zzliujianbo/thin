//! Use muted foregrounds on the terminal's own canvas. Reserve the
//! high-contrast color transition for foreground tools.
//! Only the renderer emits SGR. User and model text is sanitized separately.
const std = @import("std");
const activity = @import("../presentation/activity.zig");

pub const reset = "\x1b[0m";
/// Terminal inverse for the selected approval choice: a block with the
/// terminal's own foreground/background, so it follows light and dark themes.
pub const reverse = "\x1b[7m";
// Reserve orange for the wordmark and small interactive elements. Text,
// including Markdown headings, keeps the quieter sand accent.
pub const brand = "\x1b[38;2;255;104;0m";
pub const prompt_marker = "\x1b[38;5;208m";
pub const running = "\x1b[38;5;172m";
pub const selection = "\x1b[38;5;215m";
pub const accent = "\x1b[38;5;180m";
pub const progress_unknown = "\x1b[39m"; // Terminal-default text; unknown is not 0%.

pub fn progressTone(permille: u128) [3]u8 {
    return occupancy(.dark, permille);
}

pub fn occupancy(mode: Mode, permille: u128) [3]u8 {
    const p: u32 = @intCast(@min(permille, 1000));
    const base: [3]u32 = if (mode == .light) .{ 55, 64, 68 } else .{ 204, 208, 210 };
    const sand: [3]u32 = if (mode == .light) .{ 133, 86, 34 } else .{ 215, 175, 135 };
    const rose: [3]u32 = if (mode == .light) .{ 155, 55, 54 } else .{ 215, 135, 135 };
    // Ease into sand over 40–50% and rose over 70–80%.
    const from = if (p <= 500) base else sand;
    const to = if (p <= 500) sand else rose;
    const t = @min(100, p -| @as(u32, if (p <= 500) 400 else 700));
    var rgb: [3]u8 = undefined;
    for (from, to, &rgb) |lo, hi, *channel| channel.* = @intCast((lo * (100 - t) + hi * t + 50) / 100);
    return rgb;
}

pub const strong = "\x1b[1m";
pub const heading = strong ++ accent;
pub const muted = "\x1b[38;5;245m";
pub const thinking = "\x1b[38;5;103m";
pub const live_text = "\x1b[38;5;116m";
pub const md_dim = "\x1b[39m\x1b[2m";
pub const italic = "\x1b[3m";
pub const quick = "\x1b[38;5;43m" ++ italic;
pub const quote = md_dim ++ italic;
pub const queue_body = "\x1b[38;5;249m" ++ italic;
pub const tool_name = "\x1b[38;5;110m";
pub const link = "\x1b[4m" ++ tool_name;
pub const inline_code = "\x1b[38;5;182m";
pub const command = inline_code;
pub const code = "\x1b[38;5;108m";
pub const table_header = strong;
pub const bullet = inline_code;
pub const user_background = "\x1b[48;2;38;46;50m";
pub const user = "\x1b[38;5;252m" ++ user_background;

pub const success = "\x1b[38;5;115m";
pub const answer = strong ++ success;
pub const warning = "\x1b[38;5;186m";
pub const failure = "\x1b[38;5;174m";
pub const caution = "\x1b[38;5;179m";
pub const diff_added = code;
pub const diff_removed = failure;
pub const approval_allow = "\x1b[30;48;5;180m";
pub const duration = "\x1b[38;5;109m";

fn palette(comptime indices: []const u8) [indices.len][]const u8 {
    var colors: [indices.len][]const u8 = undefined;
    for (indices, 0..) |index, i| colors[i] = std.fmt.comptimePrint("\x1b[38;5;{d}m", .{index});
    return colors;
}

/// Sampled on existing composer frames. Older phases stay at the muted tone.
pub fn phaseTone(elapsed_ms: ?u64) []const u8 {
    const tones = comptime palette(&.{ 252, 250, 248, 247, 246 });
    const index = (elapsed_ms orelse return muted) / 60;
    return if (index < tones.len) tones[index] else muted;
}

// Keep the same phase count and cadence across all throughput bands.
pub const model_flow = palette(&.{ 247, 248, 249, 250, 250, 180, 180, 180, 250, 249, 248, 247 });
pub const model_slow = palette(&.{ 174, 174, 175, 175, 181, 181, 181, 181, 175, 175, 174, 174 });
pub const model_fast = palette(&.{ 108, 108, 109, 109, 115, 115, 151, 115, 115, 109, 109, 108 });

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
        .minimal => live_text,
        .low => success,
        .medium => reset,
        .high => tool_name,
        .xhigh => "\x1b[38;5;146m",
        .max => inline_code,
    };
}

/// A small warm pulse for the busy marker. The idle composer is static.
pub const command_pulse = palette(&.{ 208, 209, 209, 215, 215, 215, 209, 209 });

// The solid and hollow bullets share a single cell. Pick the shape from
// the same fade step as the color so neither needs a separate timer.
pub const Dot = struct { tone: []const u8, glyph: []const u8 };
pub const steady_dot = Dot{ .tone = running, .glyph = "•" };
pub const current_step_dot = Dot{ .tone = prompt_marker, .glyph = steady_dot.glyph };

// Align panel effects on one clock. Offset the colors, never the wakeups.
pub const panel_interval_ms: u16 = 100;
pub const panel_steps = 30;
pub const sweep_steps = 20;
pub const panel_band = palette(&.{ 250, 249, 248, 247, 246 });
pub const preview_band = palette(&.{ 195, 159, 153, 152 });
pub const active_pulse = palette(&.{ 245, 246, 247, 248, 249, 249, 248, 247, 246, 245 });
const child_pulse = palette(&.{ 245, 246, 247, 248, 249, 250, 251, 252, 252, 251, 250, 249, 248, 247, 246, 245 });
pub const check_interval_ms: u16 = 200;
pub const check_flash = palette(&.{ 157, 150 });

pub fn panelWaitMs(now: u64) u16 {
    return panel_interval_ms - @as(u16, @intCast(now % panel_interval_ms));
}

pub fn panelPhase(now: u64, id: u64) usize {
    return @intCast((now / panel_interval_ms + (id % panel_steps) * 7) % panel_steps);
}

pub fn activeTone(phase: usize) []const u8 {
    return active_pulse[phase * active_pulse.len / panel_steps];
}

const heading_dot_steps = 500 / panel_interval_ms;

pub fn backgroundDot(phase: usize) Dot {
    return if (phase / heading_dot_steps % 2 == 0) steady_dot else .{ .tone = muted, .glyph = "◦" };
}

pub fn headingWaitMs(now: u64) u16 {
    const phase = panelPhase(now, 0);
    var wait = panelWaitMs(now);
    // During the sweep pause, wake for the next dot or label change.
    if (phase >= sweep_steps) {
        var next = phase + 1;
        while (next < panel_steps and next / heading_dot_steps == phase / heading_dot_steps and
            std.mem.eql(u8, activeTone(phase), activeTone(next))) : (next += 1)
            wait += panel_interval_ms;
    }
    return wait;
}

pub fn neutralPulse(now: u64, id: u64) []const u8 {
    return child_pulse[(now / panel_interval_ms + (id % child_pulse.len) * 5) % child_pulse.len];
}

// Hold both colors long enough to read and precompute the fade.
pub const dot_interval_ms: u16 = 20;
const dot_hold_steps = 12;
const dot_fade_steps = 12;
const dot_half_steps = dot_hold_steps + dot_fade_steps;
pub const dot_period_ms = 2 * dot_half_steps * dot_interval_ms;

fn dotPalette(comptime orange: [3]u8, comptime neutral: [3]u8) [dot_fade_steps + 1][]const u8 {
    @setEvalBranchQuota(100_000);
    var colors: [dot_fade_steps + 1][]const u8 = undefined;
    for (&colors, 0..) |*color, i| {
        const t = (1 - @cos(std.math.pi * @as(f64, @floatFromInt(i)) / dot_fade_steps)) / 2;
        var rgb: [3]u8 = undefined;
        for (&rgb, orange, neutral) |*channel, from, to| {
            channel.* = @intFromFloat(@round(@as(f64, @floatFromInt(from)) * (1 - t) + @as(f64, @floatFromInt(to)) * t));
        }
        color.* = std.fmt.comptimePrint("\x1b[38;2;{d:0>3};{d:0>3};{d:0>3}m", .{ rgb[0], rgb[1], rgb[2] });
    }
    return colors;
}

const dark_dot = dotPalette(.{ 255, 124, 16 }, .{ 255, 249, 239 });
const light_dot = dotPalette(.{ 195, 76, 0 }, .{ 48, 53, 60 });

// Start each call on orange while keeping fades aligned to the command band.
pub fn dotElapsed(now_ms: u64, started_ms: u64) u64 {
    return now_ms -| (started_ms - started_ms % dot_interval_ms);
}

pub fn dotWaitMs(elapsed_ms: u64) u16 {
    const phase: u16 = @intCast(elapsed_ms % (dot_period_ms / 2));
    const hold_ms = dot_hold_steps * dot_interval_ms;
    if (phase <= hold_ms) return hold_ms + dot_interval_ms - phase;
    return dot_interval_ms - phase % dot_interval_ms;
}

pub fn runningDot(mode: Mode, elapsed_ms: u64) Dot {
    const step: usize = @intCast(elapsed_ms % dot_period_ms / dot_interval_ms);
    const fade = (step % dot_half_steps) -| dot_hold_steps;
    const index = if (step < dot_half_steps) fade else dot_fade_steps - fade;
    return .{
        .tone = if (mode == .light) light_dot[index] else dark_dot[index],
        .glyph = if (index >= dot_fade_steps / 2) "◦" else steady_dot.glyph,
    };
}

/// Fade the moving highlight into the command's normal gray. The 15 cells
/// keep their existing positions and timing, with no changes to glyphs.
pub const flow_band = palette(&.{ 252, 251, 250, 249, 249, 248, 248, 248, 247, 247, 247, 246, 246, 246, 246 });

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
        172, 208, 209, 215 => 130, // dark orange, steady on light backgrounds
        180 => 94, // sand
        179, 186 => 58, // warning
        43 => 29, // quick questions
        103 => 60, // thinking
        116 => 23, // live text
        110 => 25, // tools and links
        195 => 17, // preview highlight on a light terminal
        159 => 18,
        153 => 24,
        152 => 25,
        109 => 24, // durations
        182 => 54, // commands
        146 => 61,
        108, 115, 151 => 22, // code and success
        157 => 34,
        150 => 28,
        174 => 88,
        175 => 89,
        181 => 95,
        // Reverse the gray ramp so the moving head is darkest on paper.
        245...252 => 242 - (index - 245),
        else => index,
    };
}

pub fn applyLight(frame: []u8) void {
    const fg = "\x1b[38;5;";
    const light_brand = "\x1b[38;2;175;075;0m";
    comptime std.debug.assert(light_brand.len == brand.len);
    const background = "\x1b[48;5;00000255m";
    comptime std.debug.assert(background.len == user_background.len);
    var offset: usize = 0;
    while (std.mem.findScalarPos(u8, frame, offset, '\x1b')) |start| {
        offset = start + 1;
        const rest = frame[start..];
        if (std.mem.startsWith(u8, rest, user_background)) {
            @memcpy(rest[0..background.len], background);
            continue;
        }
        if (std.mem.startsWith(u8, rest, brand)) {
            @memcpy(rest[0..brand.len], light_brand);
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
