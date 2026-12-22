//! Parse slash commands and lay out directory candidates.
const std = @import("std");
const command_menu_module = @import("command_menu.zig");
const directories = @import("directory_candidates.zig");
const text = @import("text.zig");

// A normal user request, not a shell command or a new permission mode.
const review_scope = "只报告问题，不修改文件、提交或推送。不得更新项目记忆。按用户使用的语言回复。";
pub const review_prompt = "请审查当前项目的未提交改动，包括暂存、未暂存和相关的未跟踪源码。" ++ review_scope ++ "按严重程度列出有依据的缺陷或回归，注明文件、行号、触发条件和影响。未跑测试也可以审查，区分静态判断与实际验证。没有发现问题就直说；没有待审改动时不要改审其他提交。";

pub fn reviewArguments(command: []const u8) ?[]const u8 {
    const prefix = "/review";
    if (!std.mem.startsWith(u8, command, prefix)) return null;
    const rest = command[prefix.len..];
    if (rest.len != 0 and !std.ascii.isWhitespace(rest[0])) return null;
    return std.mem.trim(u8, rest, " \t");
}

pub fn gitReviewPrompt(a: std.mem.Allocator, commit: @import("git_review.zig").Commit) ![]u8 {
    const review_rules = "包括暂存、未暂存和相关未跟踪源码，" ++ review_scope ++ "按严重程度说明文件、行号、触发条件和影响，区分静态判断与实际验证。若基线不可用，请说明原因，不要换用其他提交。";
    return if (commit.parent) |parent|
        std.fmt.allocPrint(a, "请审查从所选提交 {s}（包含该提交）到当前工作区的净变化。比较基线为其第一父提交 {s}。" ++ review_rules, .{ commit.id, parent })
    else
        std.fmt.allocPrint(a, "请审查从所选根提交 {s}（包含该提交）到当前工作区的净变化，以空树为基线。" ++ review_rules, .{commit.id});
}

pub fn slashToken(command: []const u8, comptime token: []const u8) bool {
    return std.mem.eql(u8, command, token) or std.mem.startsWith(u8, command, token ++ " ") or std.mem.startsWith(u8, command, token ++ "\t");
}

pub fn modelCommand(command: []const u8) bool {
    return slashToken(command, "/model");
}

pub const directoryTextSafe = directories.textSafe;

/// The caller has recognized /cd. Only its run of ASCII separators is syntax;
/// from the first path byte onward (including after ./), everything is literal.
pub fn directoryArgument(command: []const u8) []const u8 {
    return std.mem.trimStart(u8, command["/cd".len..], " ");
}

const input_text = @import("../util/input_text.zig");
pub const commandStart = input_text.commandStart;
pub const slashName = input_text.slashName;
pub const historyPrompt = input_text.historyPrompt;

pub fn singleCommandLine(raw: []const u8) bool {
    return std.mem.findAny(u8, raw, "\x00\r\n\x0b\x0c") == null and std.mem.find(u8, raw, "\u{85}") == null and
        std.mem.find(u8, raw, "\u{2028}") == null and std.mem.find(u8, raw, "\u{2029}") == null;
}

pub const DirectoryMenu = struct {
    project: []const u8,
    partial: []const u8,
    items: [][]const u8,
    moved: bool = false,

    /// The popup paints the leaf; editing and switching retain the complete
    /// spelling, including the user's relative or ~/ prefix.
    pub fn rows(self: DirectoryMenu, a: std.mem.Allocator, index: usize, cols: usize, limit: usize) !command_menu_module.Rows {
        const count = @min(10, limit, self.items.len);
        const start = @min(index -| count / 2, self.items.len - count);
        const lines = try a.alloc([]const u8, count); // frame arena
        var can_confirm = false;
        for (self.items[start..][0..count], lines, start..) |item, *line, i| {
            const leaf = std.fs.path.basename(item);
            // Delimit edge spaces. Also quote a literal already delimited by
            // quotes so two different names cannot acquire the same label.
            const label = if (leaf[0] == ' ' or leaf[leaf.len - 1] == ' ' or (leaf[0] == '"' and leaf[leaf.len - 1] == '"'))
                try std.json.Stringify.valueAlloc(a, leaf, .{})
            else
                leaf;
            const n = text.fitBytes(label, cols -| 2);
            line.* = try std.mem.concat(a, u8, &.{ if (i == index) "> " else "  ", label[0..n] });
            if (i == index) can_confirm = cols >= 2 and n == label.len;
        }
        return .{ .lines = lines, .selected_line = if (count != 0) index - start else null, .can_confirm = can_confirm };
    }
};
