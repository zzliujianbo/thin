//! Validate launch syntax before initializing the terminal or application.
const std = @import("std");
const cli = @import("app/cli.zig");
const interrupt = @import("platform/interrupt.zig");
const daemon = @import("daemon/entry.zig");
const text = @import("ui/text.zig");
const capabilities = @import("platform/capabilities.zig");

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        if (err == error.Canceled and interrupt.signal() != 0) return 128 + interrupt.signal();
        if (err == error.UnsupportedPlatformMode) {
            output(init.io, .stderr(), "thin: macOS supports local foreground sessions only.\n") catch {};
            return 2;
        }
        if (err == error.SessionWorkerFailureReported) return 1;
        const hint: ?[]const u8 = switch (err) {
            error.TtyRequired => "thin: run in an interactive terminal with stdin and stdout attached (no pipes or redirection). Over SSH, use: ssh -tt HOST thin\n",
            error.DaemonVersionMismatch => "thin: the daemon and launcher use different protocol versions. Restart the daemon with the same Thin binary.\n",
            error.NoSessionToContinue => "No saved session here. Run thin to start one.\n",
            error.ContinueSessionBusy => "Session is already in use.\n",
            error.ManagedSessionsUnsupported => "thin: this daemon does not support --sessions. Upgrade and restart it after running tasks finish.\n",
            error.NotDaemonHello => "thin: the control socket did not identify itself as a Thin daemon. Check which process owns the socket.\n",
            error.InvalidDaemonHello => "thin: invalid response to the daemon handshake. Check which process owns the control socket.\n",
            error.DaemonHelloCommunication => "thin: lost communication during the daemon handshake. Check that the daemon is running and both use the same Thin version.\n",
            error.DaemonHelloTimeout => "thin: the daemon handshake timed out. Check whether the daemon is responding.\n",
            error.DaemonHelloRejected => "thin: the daemon rejected the handshake. Check the daemon status.\n",
            else => null,
        };
        if (hint) |message| {
            output(init.io, .stderr(), message) catch {};
            return 1;
        }
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "thin: {s}\n", .{@errorName(err)}) catch "thin: application error\n";
        output(init.io, .stderr(), message) catch {};
        return 1;
    };
}

/// Keep terminal writes cancellable even under backpressure.
pub fn output(io: std.Io, file: std.Io.File, bytes: []const u8) !void {
    const Write = struct {
        io: std.Io,
        file: std.Io.File,
        bytes: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var buffer: [4096]u8 = undefined;
            var writer = self.file.writer(self.io, &buffer);
            writer.interface.writeAll(self.bytes) catch |err| {
                self.failure = err;
                return;
            };
            writer.interface.flush() catch |err| {
                self.failure = err;
            };
        }
    };

    if (interrupt.signal() != 0) return error.Canceled;
    var write = Write{ .io = io, .file = file, .bytes = bytes };
    var future = try std.Io.concurrent(io, Write.run, .{&write});
    defer future.cancel(io); // Joins before the borrowed bytes or stack go away.
    while (!write.done.load(.acquire)) {
        if (interrupt.signal() != 0) return error.Canceled;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    future.await(io);
    if (interrupt.signal() != 0) return error.Canceled;
    if (write.failure) |err| return err;
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = cli.parse(args) catch {
        try output(init.io, .stderr(), cli.usage);
        return 2;
    };
    if (options.mode == .help) {
        try output(init.io, .stdout(), cli.help);
        return 0;
    }
    try capabilities.validate(options);
    // An SSH view has no local tty. Authenticate and negotiate the terminal
    // before opening any application/backend state. close never fakes success.
    const ssh = @import("daemon/ssh.zig");
    if (comptime capabilities.daemon) {
        if (options.ssh_owner) |owner| try ssh.initializeConnection(init.gpa, init.environ_map, owner);
    }
    defer if (comptime capabilities.daemon) {
        if (options.ssh_owner != null) ssh.close();
    };
    if (options.mode.requiresTty() and (std.c.isatty(0) != 1 or std.c.isatty(1) != 1)) return error.TtyRequired;
    if (options.mode != .sessions) try text.initLocale();
    const code = try daemon.run(init, options);
    if (comptime capabilities.daemon) {
        if (options.ssh_owner != null) try ssh.finish(code);
    }
    return code;
}
