//! Runtime entry after argument, platform and terminal checks.
//!
//! Signal-guard ownership: the worker installs its own guard (it must install
//! parent-death handling between two guard checks), the daemon installs its own,
//! and interactive client modes are guarded here exactly once.

const std = @import("std");
const cli = @import("../app/cli.zig");
const interrupt = @import("../platform/interrupt.zig");
const worker = @import("worker.zig");
const client = @import("client.zig");
const supervisor = @import("supervisor.zig");
const capabilities = @import("../platform/capabilities.zig");

pub fn run(init: std.process.Init, options: cli.Options) !u8 {
    try capabilities.validate(options);
    return switch (options.mode) {
        .help => unreachable, // Handled by the launcher before runtime initialization.
        // Only the explicit service mode starts a daemon.
        .daemon => if (comptime capabilities.daemon) supervisor.run(init, options) else error.UnsupportedPlatformMode,
        .worker => worker.run(init, options),
        // A one-shot listing has no event loop to consume captured signals.
        .sessions => client.run(init, options),
        .foreground, .ssh_view => blk: {
            var guard = try interrupt.Guard.install();
            defer guard.deinit();
            break :blk client.run(init, options);
        },
    };
}
