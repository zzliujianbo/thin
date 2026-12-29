//! 正文语义分类，不包含标题颜色/Markdown/HTML，也不将显示标签写入协议正文。

const mem = @import("std").mem;
const p = @import("../core/protocol.zig");

pub const Kind = enum { intermediate, final, incomplete };

pub fn hasVisibleText(blocks: []const p.Block) bool {
    for (blocks) |block| {
        if (block == .text and mem.trim(u8, block.text, " \t\r\n").len != 0) return true;
    }
    return false;
}

pub fn hasToolCall(blocks: []const p.Block) bool {
    for (blocks) |block| if (block == .tool_call) return true;
    return false;
}

/// 截断block列表不能证明没有tools；只有完整canonical列表可以标为final。
/// 文本字节被截断不等于block列表不完整。没有可见正文的占位记录由renderer移除。
pub fn classify(blocks: []const p.Block, blocks_complete: bool) Kind {
    if (hasToolCall(blocks)) return .intermediate;
    return if (blocks_complete) .final else .incomplete;
}
