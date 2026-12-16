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

pub const spinner_interval_ms: u64 = 60;
/// The title can advance between body frames with just a short OSC write.
pub const title_spinner_interval_ms: u64 = 30;

pub fn spinnerWaitMs(now_ms: u64, comptime interval_ms: u64) u16 {
    return @intCast(interval_ms - now_ms % interval_ms);
}

pub fn spinner(now_ms: u64) []const u8 {
    return spinnerFrame(now_ms / spinner_interval_ms);
}

pub fn titleSpinner(now_ms: u64) []const u8 {
    return spinnerFrame(now_ms / title_spinner_interval_ms);
}

/// Both clocks skip missed glyphs when the terminal falls behind.
fn spinnerFrame(step: u64) []const u8 {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    return frames[step % frames.len];
}
