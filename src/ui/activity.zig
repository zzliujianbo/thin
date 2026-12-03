//! 终端动画适配；接收端计量和色流相位使用公开展示层，点阵/工具字形仅属 TUI。

const shared = @import("../presentation.zig");
pub const Meter = shared.activity.Meter;
pub const labelInterval = shared.activity.labelInterval;
pub const Tool = shared.tools.Kind;

/// Tool name shown after the one-column status slot. It never changes between
/// the running and settled row, so the command column stays put.
pub fn toolName(kind: Tool) []const u8 {
    return switch (kind) {
        .memory => "memory",
        .bash => "bash",
        .read => "read_file",
        .write => "write_file",
        .edit => "edit_file",
        .image => "read_image",
        .background => "background",
        .other => "tool",
    };
}

/// A ten-glyph revolution takes 600ms. Derive the phase from monotonic time,
/// not the number of frames written: a slow terminal skips missed glyphs.
pub const spinner_interval_ms: u64 = 60;

pub fn spinnerWaitMs(now_ms: u64) u16 {
    return @intCast(spinner_interval_ms - now_ms % spinner_interval_ms);
}

pub fn spinner(now_ms: u64) []const u8 {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    return frames[(now_ms / spinner_interval_ms) % frames.len];
}
