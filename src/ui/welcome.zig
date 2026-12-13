//! A temporary composer header. Only non-secret display fields belong here.
//! Every line is owned by the frame arena and fits the chrome cell budget.
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const presentation = @import("presentation.zig");
const version = @import("../app/version.zig").number;
const Provider = @import("../core/providers.zig").Id;

pub const Login = union(enum) {
    saved: ?Provider,
    connected: Provider,

    pub fn provider(self: Login) ?Provider {
        return switch (self) {
            .saved => |id| id,
            .connected => |id| id,
        };
    }
};

pub const View = struct {
    project: ?[]const u8,
    home: ?[]const u8,
    model: []const u8,
    provider: ?Provider,
    alias: ?[]const u8,
    login: ?Login = null,
    can_resume: bool = true,
};

fn projectName(a: std.mem.Allocator, path: []const u8, home: ?[]const u8, room: usize) ![]const u8 {
    var value = path;
    if (home) |root| {
        const prefix = std.mem.trimEnd(u8, root, "/");
        if (prefix.len != 0 and std.mem.startsWith(u8, path, prefix) and
            (path.len == prefix.len or path[prefix.len] == '/'))
            value = try std.fmt.allocPrint(a, "~{s}", .{path[prefix.len..]});
    }
    // Keep the project basename in view even under a deep working directory.
    if (value.len > 512 or text.width(value) > room) {
        const base = std.fs.path.basename(value);
        if (base.len < value.len and room > 3)
            return std.fmt.allocPrint(a, "…/{s}", .{try presentation.singleLine(a, base, room - 2)});
    }
    return presentation.singleLine(a, value, room);
}

pub fn rows(a: std.mem.Allocator, view: View, cols: usize, budget: usize) ![]const []const u8 {
    if (budget < 2 or cols < 16) return &.{};
    var result: std.ArrayList([]const u8) = .empty;
    const ready = view.model.len != 0 and view.login == null;
    const title = if (ready) "Welcome back" else "Welcome to Thin";
    const wide = cols >= 66 and budget >= 7;
    if (wide) {
        // The >thin wordmark uses six half-block rows in three terminal lines.
        const art = [_][]const u8{
            theme.accent ++ "▀█▄ " ++ theme.reset ++ "  ██   ██    " ++ theme.accent ++ "▀▀      ",
            theme.accent ++ "  ██" ++ theme.reset ++ " ▀██▀▀ ██▀█▄ ██ ██▀█▄",
            theme.accent ++ "▄█▀ " ++ theme.reset ++ "  ▀█▄▄ ██ ██ ██ ██ ██",
        };
        const labels = [_][]const u8{ try std.fmt.allocPrint(a, theme.strong ++ "{s}", .{title}), theme.muted ++ "v" ++ version, "" };
        for (art, labels) |mark, label| {
            try result.append(a, try std.fmt.allocPrint(a, "{s}" ++ theme.reset ++ "   {s}" ++ theme.reset, .{ mark, label }));
        }
        try result.append(a, "");
    } else {
        const caption = if (cols >= 22) title else "Welcome";
        const suffix = if (cols >= 40) theme.muted ++ "  v" ++ version else "";
        const mark = theme.accent ++ ">" ++ theme.reset ++ theme.strong ++ "thin" ++ theme.reset;
        try result.append(a, try std.fmt.allocPrint(a, mark ++ "  {s}{s}" ++ theme.reset, .{ caption, suffix }));
    }
    const room = cols - 9;
    if (view.project) |path| {
        if (path.len != 0 and result.items.len + 2 <= budget) {
            const name = try projectName(a, path, view.home, room);
            try result.append(a, try std.fmt.allocPrint(a, theme.muted ++ "Project  " ++ theme.reset ++ "{s}", .{name}));
        }
    }
    if (view.login) |receipt| {
        const info = if (receipt == .saved) @import("notice.zig").Copy.login_saved else "Signed in";
        const service = if (receipt.provider()) |id| id.label() else "";
        const label = if (service.len != 0 and service.len + 5 + info.len <= cols)
            try std.fmt.allocPrint(a, "{s} · {s}", .{ service, info })
        else
            info;
        try result.append(a, try std.fmt.allocPrint(a, theme.success ++ "✓ " ++ theme.reset ++ "{s}", .{try presentation.singleLine(a, label, cols - 2)}));
    } else if (ready) {
        const name = try presentation.singleLine(a, view.model, room);
        const alias = view.alias orelse "";
        const provider = if (view.provider) |id| id.label() else if (std.mem.indexOfScalar(u8, alias, '/')) |end| alias[0..end] else "";
        const service = try presentation.singleLine(a, provider, room);
        const inline_service = service.len != 0 and text.width(name) + 5 + text.width(service) <= room;
        const suffix = if (inline_service) try std.fmt.allocPrint(a, theme.muted ++ "  ·  " ++ theme.reset ++ "{s}", .{service}) else "";
        try result.append(a, try std.fmt.allocPrint(a, theme.muted ++ "Model    " ++ theme.live_text ++ "{s}" ++ theme.reset ++ "{s}", .{ name, suffix }));
        if (service.len != 0 and !inline_service and result.items.len < budget)
            try result.append(a, try std.fmt.allocPrint(a, theme.muted ++ "Via      " ++ theme.reset ++ "{s}", .{service}));
    } else {
        try result.append(a, theme.muted ++ "Model    " ++ theme.reset ++ "—");
    }
    if (ready and cols >= 44 and result.items.len < budget) {
        if (result.items.len + 2 <= budget) try result.append(a, "");
        const model = theme.command ++ "/model" ++ theme.muted ++ "  Model";
        const sessions = theme.command ++ "   /resume" ++ theme.muted ++ "  Sessions";
        const usage = theme.command ++ "   /usage" ++ theme.muted ++ "  Usage";
        try result.append(a, if (!view.can_resume) model ++ usage ++ theme.reset else if (cols >= 56) model ++ sessions ++ usage ++ theme.reset else model ++ sessions ++ theme.reset);
    }
    return result.items;
}
