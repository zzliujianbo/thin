//! Parse launch syntax without reading configuration, environment, or session state.
const std = @import("std");
const ids = @import("session_id.zig");

const linux = @import("builtin").os.tag == .linux;

pub const usage = "Usage: thin [-h | --help | -c | --continue" ++
    (if (linux) " | --sessions | --daemon | --ssh-listen <numeric-address:port>" else "") ++ "]\n";

pub const help = usage ++ "\n" ++
    "  thin            Start an interactive session in the current directory.\n" ++
    "  -c, --continue  Continue the latest session in the current directory.\n" ++
    "  -h, --help      Show this help and exit.\n" ++
    (if (linux)
        "  --sessions      List live sessions managed by the running daemon.\n" ++
            "  --daemon        Start the daemon with a local Unix socket only.\n" ++
            "  --ssh-listen <numeric-address:port>\n" ++
            "                  Start the daemon with an additional SSH listener.\n"
    else
        "");

pub const Mode = enum {
    help,
    foreground,
    sessions,
    daemon,
    ssh_view,
    worker,

    pub fn requiresTty(self: Mode) bool {
        return switch (self) {
            .foreground => true,
            .help, .daemon, .sessions, .worker, .ssh_view => false,
        };
    }
};

pub const WorkerOwner = enum { foreground, daemon };

pub const Options = struct {
    mode: Mode = .foreground,
    continue_latest: bool = false,
    auto_refresh_models: bool = true,
    ssh_listen: ?[]const u8 = null,
    ssh_owner: ?u32 = null,
    // Private worker launch data. The child validates its owner before serving.
    worker_endpoint: ?[]const u8 = null,
    worker_session: ?ids.Id = null,
    worker_owner: WorkerOwner = .daemon,
    worker_resume: bool = false,
    worker_restore_selection: ?ids.Id = null,
};

/// The two explicit service forms are mutually exclusive. Private forms are the
/// exact argv layouts emitted by the worker and SSH spawners.
pub fn parse(args: []const [:0]const u8) !Options {
    if (args.len == 0) return error.InvalidArguments;
    if (args.len == 1) return .{};
    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        if (args.len != 2) return error.InvalidArguments;
        return .{ .mode = .help };
    }
    if (std.mem.eql(u8, args[1], "--continue") or std.mem.eql(u8, args[1], "-c")) {
        if (args.len != 2) return error.InvalidArguments;
        return .{ .continue_latest = true };
    }
    if (std.mem.eql(u8, args[1], "--sessions")) {
        if (args.len != 2) return error.InvalidArguments;
        return .{ .mode = .sessions };
    }
    if (std.mem.eql(u8, args[1], "--daemon")) {
        if (args.len != 2) return error.InvalidArguments;
        return .{ .mode = .daemon };
    }
    if (std.mem.eql(u8, args[1], "--ssh-listen")) {
        if (args.len != 3) return error.InvalidArguments;
        const address = args[2];
        const colon = std.mem.findScalarLast(u8, address, ':') orelse return error.InvalidArguments;
        const port = address[colon + 1 ..];
        if (port.len == 0 or port.len > 5) return error.InvalidArguments;
        for (port) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidArguments;
        const ip = std.Io.net.IpAddress.parseLiteral(address) catch return error.InvalidArguments;
        if (ip.getPort() == 0) return error.InvalidArguments;
        return .{ .mode = .daemon, .ssh_listen = address };
    }

    var child = args[2..];
    const no_refresh = child.len != 0 and std.mem.eql(u8, child[child.len - 1], "--no-model-auto-refresh");
    if (no_refresh) child = child[0 .. child.len - 1];

    if (std.mem.eql(u8, args[1], "--internal-ssh")) {
        if (child.len != 1 or child[0].len == 0) return error.InvalidArguments;
        for (child[0]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidArguments;
        const pid = std.fmt.parseInt(u32, child[0], 10) catch return error.InvalidArguments;
        if (pid == 0 or pid > std.math.maxInt(c_int)) return error.InvalidArguments;
        return .{ .mode = .ssh_view, .ssh_owner = pid, .auto_refresh_models = !no_refresh };
    }
    if (!std.mem.eql(u8, args[1], "--internal-worker")) return error.InvalidArguments;
    if (child.len < 3 or !std.fs.path.isAbsolute(child[0])) return error.InvalidArguments;
    var options: Options = .{
        .mode = .worker,
        .worker_endpoint = child[0],
        .worker_session = try parseId(child[1]),
        .worker_owner = std.meta.stringToEnum(WorkerOwner, child[2]) orelse return error.InvalidArguments,
        .auto_refresh_models = !no_refresh,
    };
    const tail = child[3..];
    if (tail.len == 0) return options;
    if (tail.len == 1 and std.mem.eql(u8, tail[0], "--worker-resume")) {
        options.worker_resume = true;
    } else if (tail.len == 2 and std.mem.eql(u8, tail[0], "--worker-restore-selection")) {
        options.worker_restore_selection = try parseId(tail[1]);
    } else return error.InvalidArguments;
    return options;
}

fn parseId(value: []const u8) !ids.Id {
    if (value.len != 32) return error.InvalidSessionID;
    const id: ids.Id = value[0..32].*;
    if (!ids.valid(id)) return error.InvalidSessionID;
    return id;
}
