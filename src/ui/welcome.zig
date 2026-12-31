//! A temporary composer header. Only non-secret display fields belong here.
//! Every line is owned by the frame arena and fits the chrome cell budget.
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const presentation = @import("presentation.zig");
const version = @import("../app/version.zig").number;
const Provider = @import("../core/providers.zig").Id;

pub const min_columns = 16;
pub const Ssh = struct {
    peer: ?[]const u8,
    project: []const u8,
    owner: @import("../app/cli.zig").WorkerOwner,
};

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
    chinese: bool = false,
    project: ?[]const u8,
    home: ?[]const u8,
    model: []const u8,
    provider: ?Provider,
    alias: ?[]const u8,
    login: ?Login = null,
    can_resume: bool = true,
    ssh: ?Ssh = null,
};

/// An SSH launch directory can contain arbitrary filesystem bytes. Keep
/// the absolute path unambiguous both here and in the tiny-terminal fallback.
pub fn writeSshProject(out: *std.Io.Writer, path: []const u8) !void {
    if (@import("directory_candidates.zig").textSafe(path) and std.mem.findScalar(u8, path, '\\') == null)
        return out.writeAll(path);
    for (path) |b| {
        if (b >= 0x20 and b < 0x7f and b != '\\') try out.writeByte(b) else try out.print("\\x{x:0>2}", .{b});
    }
}

fn detail(a: std.mem.Allocator, indent: usize, label: []const u8, value: []const u8) ![]const u8 {
    const gap: [11]u8 = @splat(' ');
    return std.fmt.allocPrint(a, theme.muted ++ "{s}{s}" ++ theme.reset ++ "{s}", .{ label, gap[0 .. indent - text.width(label)], value });
}

// Use spare rows for long IPv6 addresses and absolute paths. A value that
// cannot fit as a whole uses the same single-line clipping as local projects.
fn sshDetail(a: std.mem.Allocator, result: *std.ArrayList([]const u8), indent: usize, room: usize, spare: *usize, label: []const u8, value: []const u8, project: bool) !void {
    const start = result.items.len;
    var rest = value;
    while (true) {
        const n = text.fitBytes(rest, room);
        const extra = result.items.len - start;
        if (n < rest.len and (n == 0 or extra == spare.*)) {
            result.shrinkRetainingCapacity(start);
            const clipped = if (project) try projectName(a, value, null, room) else try presentation.singleLine(a, value, room);
            return result.append(a, try detail(a, indent, label, clipped));
        }
        try result.append(a, try detail(a, indent, if (extra == 0) label else "", rest[0..n]));
        if (n == rest.len) {
            spare.* -= extra;
            return;
        }
        rest = rest[n..];
    }
}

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
    if (budget < 2 or cols < min_columns) return &.{};
    var result: std.ArrayList([]const u8) = .empty;
    const ready = view.model.len != 0 and view.login == null;
    const zh = view.chinese;
    const title: []const u8 = if (zh) (if (ready) "欢迎回来" else "欢迎使用 Thin") else if (ready) "Welcome back" else "Welcome to Thin";
    const wide = cols >= 66 and budget >= @as(usize, if (view.ssh != null) 8 else 7);
    const connected = if (zh) "已通过 SSH 连接到 Thin" else "Connected to Thin via SSH";
    if (wide) {
        // The >thin wordmark uses six half-block rows in three terminal lines.
        const art = [_][]const u8{
            theme.brand ++ "▀█▄ " ++ theme.reset ++ "  ██   ██    " ++ theme.brand ++ "▀▀      ",
            theme.brand ++ "  ██" ++ theme.reset ++ " ▀██▀▀ ██▀█▄ ██ ██▀█▄",
            theme.brand ++ "▄█▀ " ++ theme.reset ++ "  ▀█▄▄ ██ ██ ██ ██ ██",
        };
        const labels = [_][]const u8{
            try std.fmt.allocPrint(a, theme.strong ++ "{s}", .{title}),
            theme.muted ++ "v" ++ version,
            if (view.ssh != null) try std.fmt.allocPrint(a, theme.muted ++ "{s}", .{connected}) else "",
        };
        for (art, labels) |mark, label| {
            try result.append(a, try std.fmt.allocPrint(a, "{s}" ++ theme.reset ++ "   {s}" ++ theme.reset, .{ mark, label }));
        }
        try result.append(a, "");
    } else {
        const caption = if (cols >= 22) title else if (zh) "欢迎" else "Welcome";
        const mark = theme.brand ++ ">" ++ theme.reset ++ theme.strong ++ "thin" ++ theme.reset;
        if (view.ssh != null and budget < 6) {
            const status = if (budget >= 5) "SSH" else if (view.ssh.?.owner == .daemon) "SSH daemon" else "SSH foreground";
            if (7 + text.width(caption) + 2 + status.len <= cols) {
                try result.append(a, try std.fmt.allocPrint(a, mark ++ "  {s}" ++ theme.muted ++ "  {s}" ++ theme.reset, .{ caption, status }));
            } else {
                try result.append(a, try std.fmt.allocPrint(a, mark ++ theme.muted ++ " {s}" ++ theme.reset, .{try presentation.singleLine(a, status, cols - 6)}));
            }
        } else {
            const suffix = if (cols >= 40) theme.muted ++ "  v" ++ version else "";
            try result.append(a, try std.fmt.allocPrint(a, mark ++ "  {s}{s}" ++ theme.reset, .{ caption, suffix }));
        }
        if (view.ssh != null and budget >= 6) {
            const status = if (cols >= text.width(connected)) connected else if (zh) "SSH 已连接" else "SSH connected";
            try result.append(a, try std.fmt.allocPrint(a, theme.muted ++ "{s}" ++ theme.reset, .{status}));
        }
    }
    const indent: usize = if (view.ssh != null and cols >= 26) 11 else 9;
    const room = cols - indent;
    const project_label = if (zh) "项目" else "Project";
    if (view.ssh) |ssh| {
        // Always reserve the final row for the model or login receipt.
        const available = budget - result.items.len - 1;
        var spare = available -| 3;
        if (available >= 2) {
            const ip = if (indent < 11) "IP" else if (zh) "客户端 IP" else "Client IP";
            try sshDetail(a, &result, indent, room, &spare, ip, ssh.peer orelse if (zh) "未知" else "unknown", false);
        }
        if (available >= 1) {
            var path: std.Io.Writer.Allocating = .init(a);
            defer path.deinit();
            try writeSshProject(&path.writer, ssh.project);
            try sshDetail(a, &result, indent, room, &spare, project_label, path.written(), true);
        }
        if (available >= 3) try result.append(a, try detail(a, indent, if (zh) "模式" else "Mode", try presentation.singleLine(a, @tagName(ssh.owner), room)));
    } else if (view.project) |path| {
        if (path.len != 0 and result.items.len + 2 <= budget) {
            const name = try projectName(a, path, view.home, room);
            try result.append(a, try detail(a, indent, project_label, name));
        }
    }
    if (view.login) |receipt| {
        const info: []const u8 = if (zh) (if (receipt == .saved) "密钥已保存" else "已登录") else if (receipt == .saved) @import("notice.zig").Copy.login_saved else "Signed in";
        const service = if (receipt.provider()) |id| id.label() else "";
        const label = if (service.len != 0 and service.len + 5 + info.len <= cols)
            try std.fmt.allocPrint(a, "{s} · {s}", .{ service, info })
        else
            info;
        try result.append(a, try std.fmt.allocPrint(a, theme.muted ++ "✓ " ++ theme.reset ++ "{s}", .{try presentation.singleLine(a, label, cols - 2)}));
    } else if (ready) {
        const name = try presentation.singleLine(a, view.model, room);
        const alias = view.alias orelse "";
        const provider = if (view.provider) |id| id.label() else if (std.mem.indexOfScalar(u8, alias, '/')) |end| alias[0..end] else "";
        const service = try presentation.singleLine(a, provider, room);
        const inline_service = service.len != 0 and text.width(name) + 5 + text.width(service) <= room;
        const model = if (inline_service) try std.fmt.allocPrint(a, "{s}" ++ theme.muted ++ "  ·  " ++ theme.reset ++ "{s}", .{ name, service }) else name;
        try result.append(a, try detail(a, indent, if (zh) "模型" else "Model", model));
        if (service.len != 0 and !inline_service and result.items.len < budget)
            try result.append(a, try detail(a, indent, if (zh) "服务商" else "Via", service));
    } else {
        try result.append(a, try detail(a, indent, if (zh) "模型" else "Model", "—"));
    }
    if (ready and cols >= 44 and result.items.len < budget) {
        if (result.items.len + 2 <= budget) try result.append(a, "");
        if (zh) {
            const links = if (view.can_resume) (if (cols >= 56) "/model  模型   /resume  会话   /help  帮助" else "/resume  会话   /help  帮助") else "/model  模型   /help  帮助";
            try result.append(a, try std.fmt.allocPrint(a, theme.muted ++ "{s}" ++ theme.reset, .{links}));
            return result.items;
        }
        const model = theme.reset ++ "/model" ++ theme.muted ++ "  Model";
        const sessions = theme.reset ++ "   /resume" ++ theme.muted ++ "  Sessions";
        const usage = theme.reset ++ "   /usage" ++ theme.muted ++ "  Usage";
        try result.append(a, if (!view.can_resume) model ++ usage ++ theme.reset else if (cols >= 56) model ++ sessions ++ usage ++ theme.reset else model ++ sessions ++ theme.reset);
    }
    return result.items;
}
