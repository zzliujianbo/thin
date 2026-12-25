//! Isolated application acceptance entry point and scenario dispatch.
const pty_approval = @import("pty_approval.zig");
const approvalCancel = pty_approval.approvalCancel;
const localCommand = pty_approval.localCommand;
const pty_driver = @import("pty_driver.zig");
const Driver = pty_driver.Driver;
const _exit = pty_driver._exit;
const abi = pty_driver.abi;
const builtin = pty_driver.builtin;
const c = pty_driver.c;
const chdir = pty_driver.chdir;
const check = pty_driver.check;
const checkPrompt = pty_driver.checkPrompt;
const checkTwoColumnTable = pty_driver.checkTwoColumnTable;
const composerKind = pty_driver.composerKind;
const darwin = pty_driver.darwin;
const dup2 = pty_driver.dup2;
const exactDraft = pty_driver.exactDraft;
const execve = pty_driver.execve;
const fork = pty_driver.fork;
const getpgid = pty_driver.getpgid;
const getsid = pty_driver.getsid;
const idleLine = pty_driver.idleLine;
const kill = pty_driver.kill;
const mkdtemp = pty_driver.mkdtemp;
const now = pty_driver.now;
const onSignal = pty_driver.onSignal;
const openpty = pty_driver.openpty;
const posix_terminal = pty_driver.posix_terminal;
const progressTail = pty_driver.progressTail;
const promptParts = pty_driver.promptParts;
const regular = pty_driver.regular;
const required = pty_driver.required;
const reset_bold = pty_driver.reset_bold;
const setsid = pty_driver.setsid;
const signal = pty_driver.signal;
const spinner_theme = pty_driver.spinner_theme;
const statusField = pty_driver.statusField;
const std = pty_driver.std;
const tcsetpgrp = pty_driver.tcsetpgrp;
const pty_frame_checks = @import("pty_frame_checks.zig");
const frameSelfCheck = pty_frame_checks.frameSelfCheck;
const pty_preview = @import("pty_preview.zig");
const toolPreview = pty_preview.toolPreview;
const pty_queue = @import("pty_queue.zig");
const queuedDraft = pty_queue.queuedDraft;
const queuedDraftAt = pty_queue.queuedDraftAt;
const queuedFile = pty_queue.queuedFile;
const queuedKey = pty_queue.queuedKey;
const queuedScenario = pty_queue.queuedScenario;
const selectionBusyFrame = pty_queue.selectionBusyFrame;
const waitAcceptedBusy = pty_queue.waitAcceptedBusy;
const pty_settings = @import("pty_settings.zig");
const globalSettings = pty_settings.globalSettings;
const imageModel = pty_settings.imageModel;
const reviewGit = pty_settings.reviewGit;
const settingsColor = pty_settings.settingsColor;
const settingsColorRange = pty_settings.settingsColorRange;
const settingsProxy = pty_settings.settingsProxy;
const settingsValuesJourney = pty_settings.settingsValuesJourney;

/// 入口：先创建本驱动独占的短运行时目录，再运行验收主体。主体返回后，只有在
/// 该目录下的 worker 端点都不再接受连接时才删除目录。
pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("THIN_PTY_SELF_CHECK")) |value| {
        try check(std.mem.eql(u8, value, "1"));
        try frameSelfCheck();
        std.debug.print("PTY_FRAME_SELF_CHECK=ok\n", .{});
        return;
    }
    // 前台实例会为自己启动 AF_UNIX worker，其 socket 位于
    // `$XDG_RUNTIME_DIR/thin/workers/<instance>.sock`。未设置时产品会回落到共享的
    // `/tmp/thin-<uid>`；因此这里在 fork 之前创建本驱动独占的短绝对运行时目录。
    // mkdtemp 已给出 0700 且属于本 UID 的真实目录，正是产品要求的形态。
    var runtime_buf: [32]u8 = undefined;
    const runtime_template = "/tmp/tn-XXXXXX";
    @memcpy(runtime_buf[0..runtime_template.len], runtime_template);
    runtime_buf[runtime_template.len] = 0;
    const runtime_z = mkdtemp(runtime_buf[0..runtime_template.len :0].ptr) orelse return error.RuntimeDirectoryNotCreated;
    const runtime_path = std.mem.span(runtime_z);
    // 最长实际路径为 <base>/thin/workers/<32 hex>.sock；保守按 14+32+5 预留 AF_UNIX 上限。
    try check(std.fs.path.isAbsolute(runtime_path));
    try check(runtime_path.len + 14 + 32 + 5 <= 107);
    const runtime_stat = try std.Io.Dir.cwd().statFile(init.io, runtime_path, .{});
    try check(@backingInt(runtime_stat.permissions) & 0o777 == 0o700);

    const body_result: anyerror!void = runBody(init, runtime_path);
    // worker 由 process.run 放入独立 process group：直属子进程被 kill/reap、
    // PDEATHSIG 的 TERM 都是异步清理，因此不能靠 defer 顺序断言 worker 已退出。
    // 删除目录前必须观察到这些 socket 不再接受连接。Thin 正常结束会自己 join
    // 全部 worker，所以快路径立即完成；超时则显式失败并保留目录用于取证。
    waitWorkersGone(init, runtime_path) catch |err| {
        std.debug.print("PTY_RUNTIME_KEPT {s}\n", .{runtime_path});
        return err;
    };
    try std.Io.Dir.cwd().deleteTreeMinStackSize(init.io, runtime_path);
    return body_result;
}

/// 有界等待本驱动 runtime 下的 worker 端点全部消失。只读自己的目录、只做连接
/// 探测：不扫描系统、不发任何 PID 信号，也不把超时当成功。
fn waitWorkersGone(init: std.process.Init, runtime: []const u8) !void {
    const a = init.arena.allocator();
    const workers = try std.fmt.allocPrint(a, "{s}/thin/workers", .{runtime});
    const until = now() + 10_000;
    while (true) {
        var live: usize = 0;
        scan: {
            var dir = std.Io.Dir.cwd().openDir(init.io, workers, .{ .iterate = true }) catch |err| switch (err) {
                // 没有 worker 目录即代表本次运行从未启动 worker。
                error.FileNotFound, error.NotDir => break :scan,
                else => return err,
            };
            defer dir.close(init.io);
            var it = dir.iterateAssumeFirstIteration();
            while (try it.next(init.io)) |entry| {
                if (!std.mem.endsWith(u8, entry.name, ".sock")) continue;
                const endpoint = try std.fmt.allocPrint(a, "{s}/{s}", .{ workers, entry.name });
                if (try endpointAccepts(init, endpoint)) live += 1;
            }
        }
        if (live == 0) return;
        if (now() >= until) return error.WorkerEndpointsStillLive;
        // fd 为 -1 的 pollfd 会被忽略，这里充当 5 毫秒有界让步。
        var idle = [_]c.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
        _ = c.poll(&idle, 1, 5);
    }
}

/// 单个端点是否仍接受连接；拒绝或已消失即视为该 worker 已退出。
fn endpointAccepts(init: std.process.Init, path: []const u8) !bool {
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = std.Io.net.UnixAddress.connect(&address, init.io) catch |err| switch (err) {
        error.ConnectionRefused, error.FileNotFound => return false,
        else => return err,
    };
    stream.close(init.io);
    return true;
}

fn runBody(init: std.process.Init, runtime_path: []const u8) !void {
    const a = init.arena.allocator();
    const bin = try a.dupeSentinel(u8, try required(init, "THIN_APP_BIN"), 0);
    const project = try a.dupeSentinel(u8, try required(init, "THIN_APP_TEST_PROJECT"), 0);
    const home = try required(init, "THIN_APP_TEST_HOME");
    const url = try required(init, "THIN_APP_TEST_URL");

    // 测试 URL 必须指向本机 127.0.0.1 的 http 地址，且不能带 userinfo/query/fragment，防止测试误连外部服务。
    const uri = try std.Uri.parse(url);
    const host = uri.host orelse return error.UnsafeFixtureUrl;
    const host_text = switch (host) {
        .raw, .percent_encoded => |value| value,
    };
    try check(std.mem.eql(u8, uri.scheme, "http") and std.mem.eql(u8, host_text, "127.0.0.1") and uri.port != null and uri.port != 0 and uri.user == null and uri.password == null and uri.query == null and uri.fragment == null);
    try check(std.fs.path.isAbsolute(bin) and std.fs.path.isAbsolute(project) and std.fs.path.isAbsolute(home));

    // HOME 必须与进程环境中的 HOME 一致，保证应用读取的是测试目录。
    try check(std.mem.eql(u8, home, try required(init, "HOME")));

    const mode = try required(init, "THIN_APP_TEST_MODE");
    const home_env = try a.dupeSentinel(u8, try std.fmt.allocPrint(a, "HOME={s}", .{home}), 0);

    // All child environment bytes are prepared before fork.
    const timezone = init.environ_map.get("THIN_APP_TEST_TZ") orelse "UTC0";
    try check(std.mem.eql(u8, timezone, "UTC0") or std.mem.eql(u8, timezone, "UTC-8"));
    const timezone_env = try a.dupeSentinel(u8, try std.fmt.allocPrint(a, "TZ={s}", .{timezone}), 0);

    const runtime_env = try a.dupeSentinel(u8, try std.fmt.allocPrint(a, "XDG_RUNTIME_DIR={s}", .{runtime_path}), 0);

    const env = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", home_env, "LANG=C.UTF-8", "TERM=xterm-256color", timezone_env, runtime_env, "THIN_FIXTURE_KEY=fixture-secret-never-log" };

    // Only rejection probes pass arguments. Use formerly valid operands so a
    // missing prompt or malformed session ID cannot explain the refusal.
    const reject_print = std.mem.eql(u8, mode, "reject-print");
    const reject_restore = std.mem.eql(u8, mode, "restore-selection") or std.mem.eql(u8, mode, "restore-idle") or std.mem.eql(u8, mode, "restore-no-key") or std.mem.eql(u8, mode, "restore-failure");
    const argv: [*:null]const ?[*:0]const u8 = if (reject_print)
        &[_:null]?[*:0]const u8{ bin, "--print", "unused-prompt" }
    else if (reject_restore)
        &[_:null]?[*:0]const u8{ bin, "--restore-selection", "0123456789abcdef0123456789abcdef" }
    else
        &[_:null]?[*:0]const u8{bin};

    var master: c_int = undefined;
    var slave: c_int = undefined;

    var size = std.mem.zeroes(c.winsize);
    size.col = if (std.mem.startsWith(u8, mode, "settings-command-") and !std.mem.eql(u8, mode, "settings-command-stable")) 160 else 80;
    size.row = 24;

    // Darwin revokes a controlling PTY when its session leader exits. The
    // disposable DRIVER, not Thin, must own this session through finish().
    // Node must launch it detached:true with piped/non-TTY stdin and stdout.
    // Refuse an attached invocation BEFORE acquiring any controlling terminal.
    var ignore_action = std.mem.zeroes(c.Sigaction);
    var default_action = std.mem.zeroes(c.Sigaction);
    if (darwin) {
        if (builtin.cpu.arch != .x86_64) return error.IntelDarwinFixtureRequired;
        if (getsid(0) != c.getpid() or c.isatty(0) == 1 or c.isatty(1) == 1)
            return error.DetachedNonTtyDriverRequired;
        ignore_action.handler = .{ .handler = c.SIG.IGN };
        default_action.handler = .{ .handler = c.SIG.DFL };
        try check(c.sigemptyset(&ignore_action.mask) == 0);
        try check(c.sigemptyset(&default_action.mask) == 0);
        // Keep HUP ignored until process exit, including all PTY close/error
        // paths. Thin resets it below, so product signal behavior is unchanged.
        try check(c.sigaction(.HUP, &ignore_action, null) == 0);
        try check(c.sigaction(.TTOU, &ignore_action, null) == 0);
    }

    // 创建 PTY 对，初始窗口尺寸为 80x24。
    try check(openpty(&master, &slave, null, null, &size) == 0);

    // handed_off 为 false 时由 errdefer 关闭 fd；一旦交给 Driver，所有权转移，由 Driver.deinit 负责。
    var handed_off = false;
    errdefer if (!handed_off) {
        _ = c.close(master);
        _ = c.close(slave);
    };

    // Only this just-created slave may become the driver's controlling TTY.
    // Retain both original descriptors until Thin exits and finish verifies
    // restoration; reopening a revoked slave would produce false evidence.
    if (darwin) try check(c.ioctl(slave, @as(c_int, 0x20007461), @as(c_int, 0)) == 0);

    var original: abi.Termios = undefined;
    try check(abi.tcgetattr(slave, &original) == 0);
    const flags = c.fcntl(slave, c.F.GETFL);
    try check(flags >= 0);

    // Target O_NONBLOCK, preserving all other master file status flags.
    const master_flags = c.fcntl(master, c.F.GETFL);
    try check(master_flags >= 0);
    const nonblock: c_int = @intCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    try check(c.fcntl(master, c.F.SETFL, master_flags | nonblock) == 0);

    // Keep rejection captures empty so they must contain only usage text.
    if (!reject_print and !reject_restore) {
        const seed = regular.prior ++ "\r\n";
        try check(c.write(slave, seed.ptr, seed.len) == seed.len);
    }

    // fork 之后子进程只能调用 async-signal-safe 的 libc 函数。
    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        // Async-signal-safe libc ONLY; all strings/argv/env prepared before fork.
        _ = c.close(master);
        if (darwin) {
            // Do not setsid: the driver must outlive Thin's controlling session.
            // A background group's tcsetpgrp would stop on SIGTTOU unless ignored.
            if (c.sigaction(.TTOU, &ignore_action, null) != 0) _exit(120);
            if (c.setpgid(0, 0) != 0) _exit(120);
            if (tcsetpgrp(slave, c.getpid()) != 0) _exit(121);
            if (c.sigaction(.TTOU, &default_action, null) != 0) _exit(120);
            if (c.sigaction(.HUP, &default_action, null) != 0) _exit(120);
        } else {
            // Linux keeps its original child-owned session/TIOCSCTTY path.
            if (setsid() < 0) _exit(120);
            if (c.ioctl(slave, @as(c_int, 0x540e), @as(c_int, 0)) < 0) _exit(121);
        }
        // 将 slave 复制到 stdin/stdout/stderr。
        if (dup2(slave, 0) < 0 or dup2(slave, 1) < 0 or dup2(slave, 2) < 0) _exit(122);
        if (slave > 2) _ = c.close(slave);
        if (chdir(project) != 0) _exit(123);
        // execve 成功不会返回；返回则说明失败，以 124 退出，由父进程的 waitText/finish 发现。
        _ = execve(bin, argv, &env);
        _exit(124);
    }

    // Transfer PID AND fds before any fallible parent group/foreground setup:
    // even a setup failure must kill/reap this exact child within two seconds.
    var d = Driver{ .master = master, .slave = slave, .pid = pid, .project = project, .io = init.io, .original = original, .flags = flags, .columns = size.col, .screens = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    handed_off = true;
    defer d.deinit();

    // 父进程安装 SIGTERM 与 SIGINT 处理器，使驱动在收到外部中断时能中止等待并清理子进程。
    _ = signal(@backingInt(c.SIG.TERM), onSignal);
    _ = signal(@backingInt(c.SIG.INT), onSignal);

    if (darwin) {
        // Both sides establish the same group/foreground to close scheduling
        // races. An already-exec'd child may reject setpgid (EACCES), but its
        // exact owned group must still be verified before proceeding.
        if (c.setpgid(pid, pid) != 0) try check(getpgid(pid) == pid);
        try check(tcsetpgrp(slave, pid) == 0);
    }

    if (std.mem.eql(u8, mode, "output")) {
        // Submit the fixture's large answer through the foreground composer,
        // then stop reading. Startup bytes alone are not backpressure.
        try d.waitIdle(0);
        try d.send("large-output\r");
        var writable = [_]c.pollfd{.{ .fd = slave, .events = c.POLL.OUT, .revents = 0 }};
        var pause = [_]c.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
        const fill_until = now() + 10000;
        while (true) {
            const result = c.poll(&writable, 1, 0);
            if (result == 0) break;
            try check(result > 0 and writable[0].revents == c.POLL.OUT);
            if (now() >= fill_until) return error.OutputBackpressureTimeout;
            _ = c.poll(&pause, 1, 5);
        }

        // 在子进程阻塞写入时发送 SIGINT，验证取消路径不会被未读取的输出卡住。
        try check(d.owned and kill(d.pid, @backingInt(c.SIG.INT)) == 0);
        const until = now() + 2000;
        // Unlike one-shot stdout, the foreground TUI must still write its
        // terminal-leave sequence. Resume reading only *after* the signal.
        while (d.owned and now() < until) try d.drain(5);
        if (d.owned) return error.OutputCancellationTimeout;

        // 期望退出码 130（128 + SIGINT）。
        try d.finish(130);
        return;
    }

    // A startup refusal before task admission must fail closed: the owned
    // child never reaches a composer, so finish on the real child and check its
    // exit/termios cleanup rather than waiting for banner or idle.
    if (std.mem.eql(u8, mode, "log-owner-refused") or std.mem.eql(u8, mode, "symlink-home-refused")) {
        try d.finish(1);
        const output = d.output[0..d.used];
        // Client.run 的固定前缀：拿不到执行锁时拒绝启动前台会话。
        const prefix = "thin: could not start the session worker: ";
        const reason = (std.mem.indexOf(u8, output, prefix) orelse return error.MissingStartupDiagnostic) + prefix.len;
        try check(reason < output.len and std.ascii.isAlphabetic(output[reason]));
        const subject = if (std.mem.eql(u8, mode, "log-owner-refused")) ".thin/sessions" else "~/.thin/config.json";
        try check(std.mem.indexOf(u8, output[reason..], subject) != null);
        try check(std.mem.count(u8, output, "thin: ") == 1);
        // Startup refusal: no raw mode, no frame.
        try check(std.mem.indexOfScalar(u8, output, 0x1b) == null);
        return;
    }

    // Invalid launch syntax exits before terminal setup or session lookup.
    if (reject_print or reject_restore) {
        try d.finish(2);
        const bytes = d.output[0..d.used];
        const expected = if (darwin) "Usage: thin [-h | --help | -c | --continue]" else "Usage: thin [-h | --help | -c | --continue | --sessions | --daemon | --ssh-listen <numeric-address:port>]";
        try check(std.mem.eql(u8, bytes, expected ++ "\r\n") or std.mem.eql(u8, bytes, expected ++ "\n"));
        return;
    }
    // The first owned frame appends the mode above the floating composer
    // without a version banner. Readiness is a fresh acknowledged
    // idle composer, not version text. Keep the original 10s startup budget and
    // report only fixed refusal identifiers.
    const startup_until = now() + 10000;
    d.waitIdleUntil(0, startup_until) catch |err| {
        if (!d.owned) std.debug.print("error: ChildStatus{d}\n", .{d.status});
        // Only fixed identifiers from our owned child, never captured content.
        for ([_][]const u8{ "InvalidConfig", "UnknownField", "DefaultModelUnavailable", "InvalidProvider", "InvalidModel", "NotDir", "SymlinkNotAllowed", "SpawnFailed", "CleanupFailed", "ParentGone", "MissingOwnerFd", "InvalidOwnerFd", "MissingOwnerPid", "PeerPidMismatch", "PeerUidMismatch", "PeerCredentialsUnavailable", "run in an interactive terminal", "ForegroundRequired", "AccessDenied", "FileNotFound", "NameTooLong", "InvalidPath", "DirectoryMoved", "InsecureRuntimeBase", "IdentityChanged", "SocketPathTooLong", "Timeout" }) |code| {
            if (std.mem.indexOf(u8, d.output[0..d.used], code) != null) std.debug.print("error: {s}\n", .{code});
        }
        return err;
    };
    const startup = (try d.acknowledgedScreen(0)) orelse return error.MissingStartupFrame;
    try d.checkStartupFootprint(startup);
    // The welcome uses a compact version label. Do not also emit the
    // legacy "thin <version>" line from the CLI.
    try check(std.mem.indexOf(u8, d.output[0..d.used], @import("../app/version.zig").text) == null);
    if (std.mem.startsWith(u8, mode, "test-queued-")) {
        try queuedScenario(&d, init, mode, project);
        return;
    }
    if (std.mem.startsWith(u8, mode, "review-git-")) {
        try reviewGit(&d, init, mode);
    } else if (std.mem.eql(u8, mode, "fixture-turn")) {
        const prompt = try required(init, "THIN_APP_TEST_PROMPT");
        const expect = try required(init, "THIN_APP_TEST_EXPECT");
        // One ordinary submission; neither the input echo nor a pre-submit
        // frame may satisfy the expected reply (which can be a failure).
        try check(prompt.len != 0 and expect.len != 0 and std.mem.indexOf(u8, prompt, expect) == null);
        for (prompt) |byte| try check(byte >= 0x20 and byte != 0x7f);
        const start = d.used;
        try d.send(prompt);
        try d.send("\r");
        try d.waitText(start, expect);
        const at = std.mem.indexOf(u8, d.output[start..d.used], expect).?;
        try d.waitIdle(start + at + expect.len);
        // Common idle exit below checks restoration and reports
        // the saved checkpoint ID on stderr without dumping terminal output.
    } else if (std.mem.eql(u8, mode, "auth-missing") or std.mem.eql(u8, mode, "auth-empty")) {
        // The default is resolved but not active. Its ID stays hidden, and
        // supplying its credential would suffice. Do not contact the endpoint.
        const setup = "Use /login to sign in to the selected provider.";
        try d.waitText(0, setup);
        // The warning owns exactly one row immediately before the first input
        // row, both at startup and after an acknowledged menu close.
        const initial = (try d.acknowledgedScreen(0)) orelse return error.MissingStartupFrame;
        const history_before = initial.history_len;
        try Driver.checkComposerTail(initial);
        try check(initial.row >= 1 and std.mem.indexOf(u8, &initial.grid[initial.row - 1], setup) != null);
        try check(initial.count(setup) == 1);
        for (0..2) |_| {
            const opened = d.used;
            try d.send("/");
            try d.waitVisibleFrame(opened, "/model");
            const closed = d.used;
            try d.send("\x7f");
            try d.waitVisibleFrame(closed, setup);
            const view = (try d.acknowledgedScreen(closed)) orelse return error.MissingStartupFrame;
            try Driver.checkComposerTail(view);
            try check(view.row >= 1 and std.mem.indexOf(u8, &view.grid[view.row - 1], setup) != null);
            try check(view.count(setup) == 1);
            try check(view.history_len == history_before and view.count(regular.prior) == 1);
        }
        const pending = try d.screen();
        try check(pending.visible(setup) and !pending.visible("/model"));
        try check(!pending.visible("deepseek-flash") and !pending.visible("?%"));
        try check(std.mem.startsWith(u8, &pending.grid[pending.row], "> "));
        var start = d.used;
        try d.send("/model\r");
        try d.waitFrame(start, "Search> ");
        const no_providers = try d.screen();
        try check(no_providers.visible("Search> ") and no_providers.visible(setup) and !no_providers.visible("Provider> ") and !no_providers.visible("deepseek-flash"));
        start = d.used;
        try d.send("\x1b");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/login\r");
        try d.waitFrame(start, "Provider> ");
        const login = try d.screen();
        try check(login.visible("DeepSeek") and login.visible("OpenCode Zen") and login.visible("OpenCode Go"));
        start = d.used;
        try d.send("\x1b");
        try d.waitIdle(start);
    } else if (std.mem.eql(u8, mode, "manual-compact")) {
        var start = d.used;
        try d.send("manual-first\r");
        try d.waitText(start, "manual-first-answer");
        try d.waitIdle(start);
        start = d.used;
        try d.send("manual-second\r");
        try d.waitText(start, "manual-second-answer");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/comp");
        try d.waitFrame(start, "/compact");
        start = d.used;
        try d.send("\r");
        try d.waitText(start, "Context compacted:");
        try d.waitIdle(start);
        const compacted = try d.screen();
        try check(compacted.visible("Context compacted:"));
        try check(!compacted.visible("Unknown command"));
    } else if (std.mem.eql(u8, mode, "read-error")) {
        const start = d.used;
        const reason = "FileNotFound: open missing-readme.md";
        try d.send("read-missing\r");
        try d.waitFrame(start, reason);
        try d.waitText(start, "read-error-answer");
        try d.waitIdle(start);
        const final = try d.screen();
        try check(final.count("FileNotFound") == 1);
        for (final.grid[0..final.rows], 0..) |line, row| {
            if (std.mem.indexOf(u8, &line, "#01 ~ read_file missing-readme.md") == null) continue;
            try check(row + 1 < final.rows and std.mem.eql(u8, std.mem.trimEnd(u8, &final.grid[row + 1], " "), "  ~ " ++ reason));
            break;
        } else return error.MissingToolRow;
    } else if (std.mem.eql(u8, mode, "menu-navigation")) {
        // Offline only: no message or credential is submitted. Every navigation
        // waits for a complete owned frame before a subsequent confirmation.
        try d.waitIdle(0);
        var start = d.used;
        try d.send("/");
        try d.waitFrame(start, "/login");
        // The menu can arrive before the configured prompt. Wait for the
        // complete editor row before checking their relative positions.
        _ = try d.waitCompletedDraft(start, "/");
        try d.checkMenu("/model", "%> /");
        start = d.used;
        const commands = try d.screen();
        try checkPrompt(&d, commands, "fixture-model", .idle, "/");
        // No legacy low-price marker in the decorated prompt.
        try check(std.mem.indexOf(u8, &commands.grid[commands.row], " L ") == null);
        try check(commands.visible("/model [exact-id|--refresh]  Select model"));
        // Inspect logical terminal cells, not raw SGR/padding substrings.
        var description_column: ?usize = null;
        var descriptions: usize = 0;
        for ([_][]const u8{ "Select model", "Sign in or save an API key", "Sign out of a provider", "Summarize older messages", "Global settings", "List running background jobs" }) |description| {
            var found = false;
            for (commands.grid) |line| {
                if (std.mem.indexOf(u8, &line, description)) |column| {
                    if (description_column) |expected| try check(column == expected) else description_column = column;
                    try check(!found);
                    found = true;
                }
            }
            try check(found);
            descriptions += 1;
        }
        try check(descriptions == 6);
        try d.send("\x1b[B"); // /model -> /login
        try d.waitFrame(start, "");
        start = d.used;
        try d.send("\t");
        const login_completed = try d.waitCompletedDraft(start, "/login");
        try check(!login_completed.visible("Sign in or save an API key") and !login_completed.visible("Provider> ") and !login_completed.visible("API key> "));
        start = d.used;
        try d.send("\r");
        try d.waitFrame(start, "Provider> ");
        try d.checkMenu("DeepSeek", "Provider> ");
        const providers = try d.screen();
        try check(providers.row > 0);
        try check(!providers.visible("Sign in or save an API key"));
        start = d.used;
        // One key dismisses the picker; a PTY may split separate keypresses
        // across reads. Same-read suffix protection is tested at the parser.
        try d.send("\x04");
        try d.waitIdle(start);
        try check(!(try d.screen()).visible("Provider> "));
        start = d.used;
        try d.send("/login\r");
        try d.waitFrame(start, "Provider> ");
        start = d.used;
        try d.send("\x1b[D");
        try d.waitVisibleFrame(start, "Sign in or save an API key");
        const root = try d.screen();
        try check(root.visible("/model") and root.visible("/login") and !root.visible("Provider> "));
        start = d.used;
        try d.send("\x15");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/");
        try d.waitFrame(start, "/login");
        start = d.used;
        try d.send("\x1b[B");
        try d.waitFrame(start, "");
        start = d.used;
        try d.send("\x1b[A"); // Up from /login returns to /model.
        try d.waitFrame(start, "");
        start = d.used;
        try d.send("\t");
        const model_completed = try d.waitCompletedDraft(start, "/model");
        try check(!model_completed.visible("Search> "));
        start = d.used;
        try d.send("\r");
        try d.waitFrame(start, "Search> ");
        const model_list = try d.screen();
        try check(!model_list.visible("Provider> ") and !model_list.visible("deepseek-flash") and !model_list.visible("claude-haiku"));
        try d.checkMenu("fixture-model  (", "Search> ");
        const models = try d.screen();
        try check(!models.visible("Commands") and !models.visible("Sign in or save an API key"));
        start = d.used;
        try d.send("\x1b[D"); // Model -> root (no provider stage).
        try d.waitFrame(start, "");
        const model_parent = try d.screen();
        try check(model_parent.visible("/model") and model_parent.visible("/login") and !model_parent.visible("Search> "));
        start = d.used;
        try d.send("\x15");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/co");
        try d.waitFrame(start, "Summarize older messages");
        start = d.used;
        try d.send("\t");
        const compact_completed = try d.waitCompletedDraft(start, "/compact");
        try check(!compact_completed.visible("Context compacted:"));
        start = d.used;
        try d.send("\x15");
        try d.waitIdle(start);
        try d.openAuth();
        start = d.used;
        try d.send("\x1b[200~fixture-secret-never-log\x1b[201~");
        try d.waitFrame(start, "*");
        start = d.used;
        try d.send("\x1b"); // Wipe the secret AND release paste quarantine.
        try d.waitIdle(start);
        try d.openAuth(); // Would fail if quarantine still swallowed /login.
        const empty_secret = try d.screen();
        try check(empty_secret.visible("API key> ") and !empty_secret.visible("***"));
        start = d.used;
        try d.send("\x1b");
        try d.waitIdle(start);
        start = d.used;
        try d.send("ordinary-edit");
        try d.waitFrame(start, "ordinary-edit");
        start = d.used;
        try d.send("\x15");
        try d.waitIdle(start);
        const cleared = try d.screen();
        try check(!cleared.visible("ordinary-edit"));
        start = d.used;
        try d.send("/model --refresh\r");
        try d.waitFrame(start, "NoOfficialProvider");
        // This fixture uses a custom loopback endpoint: refresh must not send
        // its credential to any official service or submit a model request.
        try check(std.mem.indexOf(u8, d.output[0..d.used], "Saved locally. Send a message to connect.") == null);
    } else if (std.mem.eql(u8, mode, "auth-go")) {
        var login_stage: usize = 1;
        errdefer std.debug.print("error: GoLoginStage{d}\n", .{login_stage});
        var start = d.used;
        try d.send("/model ");
        try d.waitFrame(start, "/model ");
        const command = try d.screen();
        try check(command.visible("/model "));
        login_stage = 2;
        start = d.used;
        try d.send("\x15");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/login\r");
        try d.waitFrame(start, "Provider> ");
        start = d.used;
        try d.send("\x1b[A"); // Wrap to the last provider; Codex remains a separate row.
        try d.waitFrame(start, ">   Alibaba Cloud Bailian");
        start = d.used;
        try d.send("\x1b[A");
        try d.waitFrame(start, ">   OpenRouter");
        start = d.used;
        try d.send("\x1b[A");
        try d.waitFrame(start, ">   OpenAI API");
        start = d.used;
        try d.send("\x1b[A");
        try d.waitFrame(start, ">   OpenAI Codex/ChatGPT");
        start = d.used;
        try d.send("\x1b[A");
        try d.waitFrame(start, ">   OpenCode Go");
        login_stage = 3;
        start = d.used;
        try d.send("\r");
        try d.waitFrame(start, "API key> ");
        login_stage = 4;
        start = d.used;
        try d.send("\x1b[200~fixture-secret-never-log\x1b[201~");
        try d.waitFrame(start, "***");
        login_stage = 5;
        start = d.used;
        try d.send("\r");
        try d.waitFrame(start, "Key saved locally");
        const saved = try d.screen();
        try check(saved.visible("Welcome to Thin") and saved.visible("/model") and !saved.visible("Signed in"));
        try check(!saved.visible("API key>") and !saved.visible("***") and !saved.visible("Provider> "));
        // No Escape/Ctrl+U unlock step: fresh text must immediately be editable.
        login_stage = 6;
        start = d.used;
        try d.send("ordinary-after-login");
        try d.waitFrame(start, "ordinary-after-login");
        login_stage = 7;
        start = d.used;
        try d.send("\x15");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/model\r");
        try d.waitFrame(start, "Search> ");
        start = d.used;
        try d.send("opencode-go/claude-haiku");
        try d.waitFrame(start, "opencode-go/claude-haiku-5-5");
        login_stage = 8;
        start = d.used;
        try d.send("\x15");
        try d.waitFrame(start, "Search> ");
        start = d.used;
        try d.send("opencode-go/kimi-k3");
        try d.waitFrame(start, "opencode-go/kimi-k3  (");
        login_stage = 9;
        start = d.used;
        try d.send("\x1b");
        try d.waitIdle(start);
    } else if (std.mem.eql(u8, mode, "exit-no-submit")) {
        // Bootstrap can ACK before configuration arrives. Do not send Ctrl-D
        // until the known model owns an acknowledged, empty composer.
        try d.waitAuthSettlement(0, "fixture-model", "off");
    } else if (std.mem.eql(u8, mode, "exit-unconfigured") or std.mem.eql(u8, mode, "exit-batched")) {
        try d.quiet(100);
    } else if (std.mem.eql(u8, mode, "exit-secret")) {
        try d.openAuth();
        const secret = d.used;
        // Empty secret input isn't the ordinary empty composer. The next
        // edit must still reach the masked field, never chat or the transcript.
        try d.send("\x04\x04fixture-secret-never-log");
        try d.waitVisibleFrame(secret, "API key> ***");
        const closed = d.used;
        try d.send("\x1b");
        try d.waitIdle(closed);
    } else if (std.mem.eql(u8, mode, "exit-recorded")) {
        // Pasted Ctrl-D is not a quit, even at the start of an empty draft.
        const pasted = d.used;
        try d.send("\x1b[200~\x04paste-proof\x1b[201~");
        try d.waitText(pasted, "paste-proof");
        const cleared = d.used;
        try d.send("\x15");
        try d.waitIdle(cleared);
        // At end Ctrl+D preserves the draft; before X it deletes forward.
        // The model fixture also checks the exact submitted user message.
        try d.send("fixture-tas\x04Xk");
        try queuedDraft(&d, a, "fixture-tasXk");
        try d.send("\x1b[D\x1b[D\x04");
        try queuedDraftAt(&d, "fixture-task", "fixture-tas".len);
        const start = d.used;
        try d.send("\r");
        try d.waitText(start, "fixture-answer");
        try d.waitIdle(start);
    } else if (std.mem.eql(u8, mode, "exit-busy") or std.mem.eql(u8, mode, "exit-busy-tool")) {
        const start = d.used;
        try d.send("exit-busy-task\r");
        if (std.mem.eql(u8, mode, "exit-busy-tool")) {
            try d.waitRunningFrame(start, "sleep 30");
        } else {
            // A busy composer alone is not evidence that Runtime accepted its
            // user or sent HTTP. Test an IN-FLIGHT request, not pre-start cancel.
            try queuedFile(&d, a, project, "exit-busy-arrived");
            try d.waitBusy(start);
        }
        try waitAcceptedBusy(&d, start);
        // The busy editor must still respond after both presses. An idle
        // redraw after an implicit cancellation cannot satisfy the spinner row.
        const probe = d.used;
        try d.send("\x04\x04busy-probe");
        try d.waitVisibleFrame(probe, "~ busy-probe");
        const busy_view = (try d.acknowledgedScreen(probe)) orelse return error.MissingPrompt;
        try checkPrompt(&d, busy_view, "fixture-model", .busy, "busy-probe");
        const cleared = d.used;
        try d.send("\x15");
        try waitAcceptedBusy(&d, cleared);
        const canceled = d.used;
        try d.send("\x1b");
        try d.waitText(canceled, "Task canceled");
        try d.waitIdle(canceled);
    } else if (std.mem.eql(u8, mode, "auth-activate")) {
        // 待激活配置指向本地 fixture。/login 使用独立的掩码输入，取消不能保存或污染聊天输入。
        try d.waitText(0, "/login");
        var start = d.used;
        try d.openAuth();
        try d.quiet(150);
        start = d.used;
        try d.send("\x1b[200~fixture-secret-never-log\x1b[201~");
        try d.quiet(150);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "saved locally") == null);
        try d.send("\x03");
        try d.quiet(150);
        try check(d.owned);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "saved locally") == null);

        // 粘贴退出后保持保护，按屏幕提示显式 Ctrl+U，避免剩余密钥字节进入普通输入。
        try d.send("\x15");
        try d.quiet(150);

        // 再次打开，粘贴本身不能保存；只有显式 Enter 才能提交，并在同一进程激活配置。
        start = d.used;
        try d.openAuth();
        try d.quiet(150);
        start = d.used;
        try d.send("\x1b[200~fixture-secret-never-log\x1b[201~");
        try d.quiet(150);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "saved locally") == null);
        try d.send("\r");
        try d.waitFrame(start, "Key saved locally");
        try check((try d.screen()).visible("Welcome to Thin"));
        try d.waitText(start, "Send a message to connect");
        try d.quiet(150);
        try d.send("\x15");
        try d.quiet(150);

        // Sign out of the exact custom alias, then reconnect in this same PTY.
        start = d.used;
        try d.send("/logout\r");
        try d.waitVisibleFrame(start, "Sign out of> ");
        try check((try d.screen()).visible(">   local"));
        start = d.used;
        try d.send("\r");
        try d.waitText(start, "Signed out of local");
        try d.waitVisibleFrame(start, "Use /login to sign in to the selected provider.");
        try d.openAuth();
        start = d.used;
        try d.send("fixture-secret-never-log\r");
        try d.waitFrame(start, "Key saved locally");
        try d.waitText(start, "Send a message to connect");

        start = d.used;
        try d.send("fixture-task\r");
        try d.waitText(start, "fixture-answer");
        try d.waitIdle(start);
    } else if (std.mem.eql(u8, mode, "log-idle")) {
        // 已配置但尚未提交：Node 检查退出后仍没有日志目录。
        try d.quiet(150);
    } else if (std.mem.eql(u8, mode, "date")) {
        const start = d.used;
        try d.send("获取时间\r");
        // 默认直接运行真实 date，不发送 y/n/t；无响应会由驱动截止时间判失败。
        try d.waitText(start, "date-completed");
        try d.waitIdle(start);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Allow once") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Completed") == null);
    } else if (std.mem.eql(u8, mode, "regular-two")) {
        // Same owned PTY, two loopback-only turns. Force the first reply into
        // scrollback; repeated input-tail redraws must not append it again.
        for ([_][]const u8{ "regular-first", "regular-second" }, 0..) |prompt, turn| {
            const start = d.used;
            try d.send(prompt);
            try d.send("\r");
            try d.waitText(start, if (turn == 0) "regular-answer-one" else "regular-answer-two");
            try d.waitIdle(start);
            try d.quiet(150);
            try d.send("tail-refresh");
            try d.quiet(150);
            try d.send("\x15");
            try d.quiet(150);
            const current = try d.screen();
            try check(current.count("regular-answer-one") == 1);
            if (turn == 1) try check(current.count("regular-answer-two") == 1);
        }
    } else if (std.mem.eql(u8, mode, "stream-native-history")) {
        try d.waitIdle(0);
        const start = d.used;
        try d.send("native-scroll-task\r");
        try d.waitFrame(start, "native-row-039");
        var stage = try d.screen();
        if (stage.history_len < 8) return error.NativeHistoryMissing;
        try check(stage.row == stage.rows - 1);
        const top = stage.history_len - 8;
        const old_history = stage.history_len;
        var pinned: [24]@TypeOf(stage.grid[0]) = undefined;
        for (&pinned, 0..) |*line, index| {
            const position = top + index;
            @memcpy(line, if (position < stage.history_len) &stage.history[position] else &stage.grid[position - stage.history_len]);
        }
        // No mouse events are sent. Observe the same absolute native viewport
        // while streaming continues beneath it, as a scrolled terminal would.
        try d.waitFrame(start, "native-row-069");
        stage = try d.screen();
        if (stage.history_len <= old_history) return error.NativeHistoryDidNotGrow;
        for (&pinned, 0..) |*line, index| {
            const position = top + index;
            const actual = if (position < stage.history_len) &stage.history[position] else &stage.grid[position - stage.history_len];
            if (!std.mem.eql(u8, line, actual)) return error.NativeHistoryChanged;
        }
        try d.waitIdle(start);
        stage = try d.screen();
        try check(stage.count("native-row-") == 70);
        try check(stage.count("native-row-000") == 1 and stage.count("native-row-069") == 1);
        try check(stage.count("Response revised") == 0);
        try check(stage.count("native-scroll-task") == 1);
    } else if (std.mem.eql(u8, mode, "stream-markdown")) {
        const initial = try d.waitCompletedDraft(0, "");
        try checkPrompt(&d, initial, "fixture-model", .idle, "");
        try Driver.checkStreamFooter(initial);
        const start = d.used;
        try d.send("stream-task\r");
        try d.waitText(start, "reasoning-stage-one");
        try d.quiet(100);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Completed") == null);
        var stage = try d.screen();
        // Check the actual streamed reasoning on the logical terminal, not
        // only Record.layout: Markdown punctuation must remain literal.
        if (!stage.visible("# **reasoning-stage-one** with `literal`")) return error.ThinkingMarkupNotLiteral;
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[38;5;103m# **reasoning-stage-one** with `literal`") != null);
        var reasoning_rows: usize = 0;
        for (stage.grid[0..stage.rows]) |line| if (std.mem.indexOf(u8, &line, "reasoning-stage-") != null or std.mem.indexOf(u8, &line, "thinking-") != null) {
            reasoning_rows += 1;
        };
        try check(reasoning_rows == 1 and stage.count("reasoning-stage-one") == 1);
        for (stage.history[0..stage.history_len]) |line| try check(std.mem.indexOf(u8, &line, "reasoning-stage-") == null and std.mem.indexOf(u8, &line, "thinking-") == null);
        try Driver.checkComposerTail(stage);
        try Driver.checkSpacing(stage, "stream-task", "reasoning-stage-one", 1);
        // The idle warning begins with "Thinking setting". The reasoning row
        // itself must have no status label, including when the footer repaints.
        for (stage.grid[0..stage.rows]) |line| {
            if (std.mem.indexOf(u8, &line, "Thinking") != null) try check(std.mem.indexOf(u8, &line, "Thinking setting not applied") != null);
        }
        try check(std.mem.indexOf(u8, d.output[start..d.used], "thin |") == null);
        for ([_][]const u8{ "thinking-old-one", "thinking-old-two", "thinking-old-three", "thinking-new-five", "thinking-new-six" }) |marker| try check(!stage.visible(marker));
        try d.waitText(start, "reasoning-stage-two");
        try d.quiet(100);
        stage = try d.screen();
        try check(stage.visible("# **reasoning-stage-two** with `literal`") and stage.count("reasoning-stage-two") == 1);
        reasoning_rows = 0;
        for (stage.grid[0..stage.rows]) |line| if (std.mem.indexOf(u8, &line, "reasoning-stage-") != null or std.mem.indexOf(u8, &line, "thinking-") != null) {
            reasoning_rows += 1;
        };
        try check(reasoning_rows == 1);
        for ([_][]const u8{ "reasoning-stage-one", "thinking-old-one", "thinking-old-two", "thinking-old-three", "thinking-new-five", "thinking-new-six" }) |marker| try check(!stage.visible(marker));
        for (stage.history[0..stage.history_len]) |line| try check(std.mem.indexOf(u8, &line, "reasoning-stage-") == null and std.mem.indexOf(u8, &line, "thinking-") == null);
        try Driver.checkSpacing(stage, "stream-task", "reasoning-stage-two", 1);
        try Driver.checkStreamFooter(stage);
        try check(!stage.visible("TPS:") and !stage.visible("tokens in:"));
        try checkPrompt(&d, stage, "fixture-model", .busy, "");
        try Driver.checkComposerTail(stage);
        try d.waitText(start, "stream-stage-one");
        try d.quiet(100);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Completed") == null);
        stage = try d.screen();
        try check(stage.visible("Orange heading") and stage.visible("stream-stage-one"));
        try Driver.checkComposerTail(stage);
        try Driver.checkSpacing(stage, "stream-task", "Orange heading", 1);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Streaming") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "History preview") == null);
        try check(!stage.visible("reasoning-stage-two"));
        // This chunk ends with an explicit Markdown paragraph break.
        try Driver.checkStreamFooter(stage);
        try Driver.checkSpacing(stage, "quote-marker", "Thinking setting not applied", 1);
        try check(!stage.visible("Enter send") and !stage.visible("Ctrl+J newline"));
        try check(std.mem.indexOf(u8, d.output[start..d.used], "[user]") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "[assistant") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[38;5;180m") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[48;2;38;46;50m") != null);
        // Do not satisfy completion with the old idle composer emitted before
        // this request. Wait for an acknowledged frame after the final delta.
        const final_start = d.used;
        try d.waitText(final_start, "stream-final-answer");
        try d.waitIdle(final_start);
        try d.quiet(100);
        stage = try d.screen();
        try check(stage.count("reasoning-stage-one") == 0 and stage.count("reasoning-stage-two") == 0);
        try check(stage.count("thinking-new-five") == 0 and stage.count("stream-final-answer") == 1);
        try Driver.checkSpacing(stage, "stream-task", "Orange heading", 1);
        try check(!stage.visible("TPS:") and !stage.visible("tokens in:") and !stage.visible("Completed"));
        try check(stage.count("Final answer") == 0 and !stage.visible("ctx ~"));
        // The capability warning stays above the editor after the final usage report.
        try checkPrompt(&d, stage, "fixture-model", .idle, "");
        // Supported inline semantics retain their styles; table pipes remain literal.
        // Confirmed inline code hides its delimiters and uses purple foreground.
        try checkTwoColumnTable(a, stage, .{ "Item", "State" }, "fixturesecond-row", "readyverified", 2, 21, "stream-final-answer");
        const markdown_output = d.output[start..d.used];
        for ([_][]const u8{ "\x1b[1m\x1b[38;5;180m", "\x1b[4m\x1b[38;5;110m", "\x1b[39m\x1b[2m", "\x1b[1m", "\x1b[38;5;108m", "exit_code=124", "exit_code=0" }, 0..) |part, part_index| {
            const found = std.mem.indexOf(u8, markdown_output, part) != null;
            if (!found) std.debug.print("Markdown assertion index: {d}\n", .{part_index}); // Safe index, never captured bytes.
            try check(found);
        }
        // The independent model-name flow may legitimately contain orange.
        try check(std.mem.indexOf(u8, markdown_output, "\x1b[38;5;215m\x1b[1mstream-stage-one") == null);
        try check(std.mem.indexOf(u8, markdown_output, "\x1b[38;5;182minline-marker\x1b[0m") != null);
        try check(std.mem.indexOf(u8, markdown_output, "`inline-marker`") == null);
        for ([_][]const u8{ "┌", "├", "┼", "└" }) |border| try check(std.mem.indexOf(u8, markdown_output, border) == null);
        // The capture also includes the composer. Only its context percentage may
        // use RGB foreground; the streamed Markdown still uses indexed colors.
        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, markdown_output, offset, "\x1b[38;2;")) |at| {
            const folder = std.fs.path.basename(d.project);
            try check(at >= folder.len and std.mem.endsWith(u8, markdown_output[0 .. at - folder.len], reset_bold ++ "@"));
            const after = (try progressTail(markdown_output[at - folder.len ..], folder, .any)) orelse return error.InvalidContextColor;
            // Busy frames keep a single separator before the spinner.
            try check(std.mem.startsWith(u8, after, spinner_theme.reset) or std.mem.startsWith(u8, after, " " ++ spinner_theme.reset));
            offset = markdown_output.len - after.len;
        }
        // Code remains foreground-only and unpadded; user background is separate.
        for ([_][]const u8{ "exit_code=124", "exit_code=0" }) |code| {
            const expected = try std.fmt.allocPrint(a, "\x1b[38;5;108m{s}\x1b[0m", .{code});
            defer a.free(expected);
            try check(std.mem.indexOf(u8, markdown_output, expected) != null);
        }
        try settingsColorRange(&d, final_start, "high", .known_low); // This response reported usage; unknown cannot stand in for RGB.
        try check(std.mem.indexOf(u8, markdown_output, "\x1b[38;5;110m>\x1b[0m") == null);
        try Driver.checkStreamFooter(stage);
        try Driver.checkComposerTail(stage);
        // With the warning taking the status slot, verify the provider numbers
        // in the read-only detail panel rather than discarding that assertion.
        const usage_start = d.used;
        try d.send("/usage\r");
        try d.waitVisibleFrame(usage_start, "Total: 102");
        const usage = (try d.acknowledgedScreen(usage_start)) orelse return error.MissingUsage;
        for ([_][]const u8{ "Total: 102", "Input: 12", "Output: 90" }) |expected| {
            for (usage.grid[0..usage.rows]) |line| {
                if (std.mem.eql(u8, std.mem.trim(u8, &line, " "), expected)) break;
            } else return error.MissingUsage;
        }
        const closed = d.used;
        try d.send("\x1b");
        try d.waitIdle(closed);
    } else if (std.mem.eql(u8, mode, "architecture-table")) {
        const start = d.used;
        try d.send("architecture-table-task\r");
        try d.waitText(start, "architecture-table-final-answer");
        try d.waitIdle(start);
        const final = try d.screen();
        try check(final.count("architecture-table-final-answer") == 1);
        try Driver.checkComposerTail(final);
        const raw = d.output[start..d.used];
        for ([_][]const u8{ "目录", "职责" }) |title| try check(std.mem.indexOf(u8, raw, title) != null);
        try checkTwoColumnTable(a, final, .{ "~~~~", "~~~~" }, "app/core/llm/tools/ui/presentation/+presentation.zigplatform/util/", null, 8, final.columns, "architecture-table-final-answer");
        for ([_][]const u8{ "┌", "┬", "┼", "└", "┴" }) |border| try check(std.mem.indexOf(u8, raw, border) == null);
        try check(std.mem.indexOf(u8, raw, "Markdown complexity limit") == null);
        try check(std.mem.indexOf(u8, raw, "Streaming") == null);
    } else if (std.mem.eql(u8, mode, "tool-icons")) {
        try d.waitIdle(0);
        // Startup already shows configured high on idle text, not the marker.
        try settingsColor(&d, 0, "high");
        const start = d.used;
        try checkPrompt(&d, (try d.acknowledgedScreen(0)).?, "fixture-model", .idle, "");
        try check(std.mem.indexOf(u8, d.output[0..start], "\x1b[38;5;110m>\x1b[0m") == null);
        try d.send("tool-icon-task\r");
        try d.waitRunningFrame(start, "sleep 1; cat r.json");
        const animation_start = d.used;
        try d.quiet(120);
        const first = try d.screen();
        try d.quiet(440);
        const second = try d.screen();
        try check(first.visible(" bash sleep 1; cat r.json") and second.visible(" bash sleep 1; cat r.json"));
        for ([_]*const regular.Screen{ first, second }) |frame| {
            try Driver.checkSpacing(frame, "tool-icon-task", " bash sleep 1; cat r.json", 1);
        }
        // One band sweeps the whole row: over the window several levels appear
        // while the status column and the command text stay put.
        var shades: usize = 0;
        for (spinner_theme.flow_band) |color| {
            if (std.mem.indexOf(u8, d.output[animation_start..d.used], color) != null) shades += 1;
        }
        try check(shades >= 2);
        // The status slot reaches solid orange and a warm white outline.
        var tones: usize = 0;
        var tick: u64 = 0;
        while (tick <= spinner_theme.dot_period_ms / 2) : (tick += spinner_theme.dot_interval_ms) {
            const dot = spinner_theme.runningDot(.dark, tick);
            if (tick != 0 and std.mem.eql(u8, dot.tone, spinner_theme.runningDot(.dark, tick - spinner_theme.dot_interval_ms).tone)) continue;
            var buf: [80]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&buf, "{s}{s}" ++ spinner_theme.tool_name ++ " bash ", .{ dot.tone, dot.glyph });
            const seen = std.mem.indexOf(u8, d.output[start..d.used], prefix) != null;
            if (tick == 0 or tick == spinner_theme.dot_period_ms / 2) try check(seen);
            if (seen) tones += 1;
        }
        try check(tones >= 3);
        try check(std.mem.indexOf(u8, d.output[start..d.used], ">_") == null);
        try Driver.checkComposerTail(first);
        try Driver.checkComposerTail(second);
        try checkPrompt(&d, first, "fixture-model", .busy, "");
        try Driver.checkStreamFooter(first);
        try d.waitRunningFrame(start, "sleep 0.6; printf ok");
        const next_pending = try d.screen();
        var completed_row: ?usize = null;
        var next_row: ?usize = null;
        for (next_pending.grid, 0..) |line, row| {
            if (std.mem.indexOf(u8, &line, " bash sleep 1; cat r.json") != null) completed_row = row;
            if (std.mem.indexOf(u8, &line, " bash sleep 0.6; printf ok") != null) next_row = row;
        }
        try check(completed_row != null and next_row != null);
        try check(next_row.? == completed_row.? + 1);
        try Driver.checkComposerTail(next_pending);
        try d.waitText(start, "tool-icon-final-answer");
        try d.waitIdle(start);
        try d.quiet(100);
        const final = try d.screen();
        try check(final.count("tool-icon-final-answer") == 1 and final.count("Final answer") == 0);
        try check(std.mem.indexOf(u8, d.output[start..d.used], spinner_theme.answer ++ "tool-icon-final-answer") != null);
        var command_rows: [3]?usize = @splat(null);
        const markers = [_][]const u8{ "#01 ~ bash sleep 1; cat r.json", "#02 ~ bash sleep 0.6; printf ok", "#03 ~ bash false; #" };
        for (final.grid, 0..) |line, row| {
            var calls_on_row: usize = 0;
            for (markers, 0..) |marker, index| if (std.mem.indexOf(u8, &line, marker) != null) {
                command_rows[index] = row;
                calls_on_row += 1;
            };
            try check(calls_on_row <= 1);
        }
        try check(command_rows[0] != null and command_rows[1] != null and command_rows[2] != null);
        try check(command_rows[1].? == command_rows[0].? + 1 and command_rows[2].? == command_rows[1].? + 1);
        try check(final.count(markers[0]) == 1 and final.count(markers[1]) == 1 and final.count(markers[2]) == 1);
        try Driver.checkComposerTail(final);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "#02 \x1b[0m\x1b[38;5;115m✓\x1b[38;5;110m bash \x1b[38;5;245msleep 0.6; printf ok") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[0m\x1b[38;5;174m✗\x1b[38;5;110m bash \x1b[38;5;174mfalse; #") != null); // Failure status; the summary clips at the full row width in its failure color.
        // The clipped target ends in dots without a duplicate trailing cross;
        // the bash failure reason owns the row below it.
        try check(std.mem.indexOf(u8, d.output[start..d.used], "...\x1b[0m") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], " ✗\x1b[0m") == null);
        try check(command_rows[2].? + 1 < final.rows and std.mem.startsWith(u8, &final.grid[command_rows[2].? + 1], "  ~ exit 1"));
        try check(final.count("exit 1") == 1);
        try Driver.checkSpacing(final, "tool-icon-final-answer", " tool call", 1);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\u{fffd}") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "bash #") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "tool-json-hidden-marker") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Running bash") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Enter send") == null);
    } else if (std.mem.eql(u8, mode, "memory-summary")) {
        const start = d.used;
        try d.send("memory-summary-task\r");
        try d.waitText(start, "memory-summary-final-answer");
        try d.waitIdle(start);
        const final = try d.screen();
        try check(final.count("~ memory write caption-note.md") == 0);
        for ([_][]const u8{ "#02 ~ memory read caption-note.md", "#03 ~ memory list core/index", "#04 ~ memory delete caption-note.md" }) |caption| {
            try check(final.count(caption) == 1);
        }
        try check(std.mem.indexOf(u8, d.output[start..d.used], "memory-summary-hidden-body") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "expected_version") == null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[0m\x1b[38;5;115m✓\x1b[38;5;110m memory \x1b[38;5;245mread caption-note.md") != null);
        try check(final.count("memory-summary-final-answer") == 1);
        try Driver.checkComposerTail(final);
    } else if (std.mem.eql(u8, mode, "file-stats")) {
        const start = d.used;
        try d.send("file-stats-task\r");
        try d.waitText(start, "file-stats-final-answer");
        try d.waitIdle(start);
        const final = try d.screen();
        var previous: ?usize = null;
        // The screen fixture renders non-ASCII glyphs as `~`; the failure marker
        // itself is asserted on the raw output below.
        for ([_][]const u8{ "#01 ~ write_file stats.txt  ~0 +5 -0 lines", "#02 ~ write_file stats.txt  ~1 +1 -1 lines", "#03 ~ read_file stats.txt  5 lines", "#04 ~ read_file stats.txt  2 lines [partial]", "#05 ~ write_file stats.txt  ~0 +0 -5 lines" }) |caption| {
            try check(final.count(caption) == 1);
            var found: ?usize = null;
            for (final.grid, 0..) |line, row| if (std.mem.indexOf(u8, &line, caption) != null) {
                found = row;
            };
            try check(found != null);
            if (previous) |row| {
                if (std.mem.endsWith(u8, caption, "[partial]")) {
                    var boundary = false;
                    try check(found.? > row);
                    for (final.grid[row + 1 .. found.?]) |line| {
                        if (std.mem.indexOf(u8, &line, "Checking partial reads and cleanup.") != null) boundary = true;
                    }
                    try check(boundary);
                } else try check(found.? == row + 1);
            }
            previous = found;
        }
        // The failed write has no count suffix, so its measured duration can
        // vary. Match the fixed status/name/path prefix and exclude count rows.
        var failure_row: ?usize = null;
        for (final.grid, 0..) |line, row| {
            if (!std.mem.startsWith(u8, &line, "#06 ~ write_file stats.txt  ") or std.mem.indexOf(u8, &line, "lines") != null) continue;
            try check(failure_row == null);
            failure_row = row;
        }
        try check(failure_row != null);
        if (previous) |row| try check(failure_row.? == row + 1);
        try check(failure_row.? + 1 < final.rows and std.mem.startsWith(u8, &final.grid[failure_row.? + 1], "  ~ "));
        previous = failure_row.? + 1;
        try check(final.count("Final answer") == 0 and final.count("file-stats-final-answer") == 1);
        try Driver.checkSpacing(final, "file-stats-task", "~ write_file stats.txt", 1);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[0m\x1b[38;5;115m✓\x1b[38;5;110m write_file \x1b[38;5;245mstats.txt") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[0m\x1b[38;5;115m✓\x1b[38;5;110m read_file \x1b[38;5;245mstats.txt") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[0m\x1b[38;5;174m✗\x1b[38;5;110m write_file \x1b[38;5;174mstats.txt") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[38;5;108m+1\x1b[38;5;245m") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[38;5;174m-1\x1b[38;5;245m") != null);
        var answer: ?usize = null;
        for (final.grid, 0..) |line, row| if (std.mem.indexOf(u8, &line, "file-stats-final-answer") != null) {
            answer = row;
        };
        // Only a blank row separates the tools and the emphasized answer.
        try check(answer != null and answer.? == previous.? + 2);
        try check(std.mem.trimEnd(u8, &final.grid[previous.? + 1], " ").len == 0);
        try check(std.mem.indexOf(u8, d.output[start..d.used], spinner_theme.answer ++ "file-stats-final-answer") != null);
        try checkPrompt(&d, final, "fixture-model", .idle, ""); // No final provider usage.
        try Driver.checkComposerTail(final);
        try check(!final.visible("ctx ~"));
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\"written_bytes\"") == null);
    } else if (std.mem.startsWith(u8, mode, "tool-preview-")) {
        try toolPreview(&d, init, mode, project);
    } else if (std.mem.startsWith(u8, mode, "settings-proxy-")) {
        try settingsProxy(&d, init, mode, project);
    } else if (std.mem.eql(u8, mode, "settings-values")) {
        try settingsValuesJourney(&d, init, project);
    } else if (std.mem.eql(u8, mode, "settings-image-model")) {
        try imageModel(&d, init, project);
    } else if (std.mem.eql(u8, mode, "settings-approval-cancel")) {
        try approvalCancel(&d);
    } else if (std.mem.startsWith(u8, mode, "settings-command-")) {
        try localCommand(&d, mode, init, project);
    } else if (std.mem.startsWith(u8, mode, "settings-global")) {
        // Handle before the historical thinking-level settings-* dispatcher.
        // No prompt, model selection, refresh or inference is submitted here.
        try globalSettings(&d, mode);
    } else if (std.mem.startsWith(u8, mode, "settings-")) {
        // All settings processes are real owned PTYs. Check an
        // acknowledged initial frame before typing; a missing preference is initialized.
        try d.waitIdle(0);
        if (std.mem.eql(u8, mode, "settings-initial")) try settingsColor(&d, 0, "off");
        if (std.mem.eql(u8, mode, "settings-cycle") or std.mem.eql(u8, mode, "settings-map")) {
            try settingsColor(&d, 0, "off");
            const levels: []const []const u8 = if (std.mem.eql(u8, mode, "settings-cycle")) &.{ "low", "high", "max", "off" } else &.{ "low", "high", "off" };
            for (levels) |level| {
                var start = d.used;
                try d.send("\x1b[Z");
                try d.waitEffortIdle(start, "fixture-model", level, false);
                try settingsColor(&d, start, level);
                start = d.used;
                try d.send("settings-task\r");
                try d.waitText(start, "settings-answer");
                try d.waitEffortIdle(start, "fixture-model", level, true);
            }
            if (std.mem.eql(u8, mode, "settings-cycle")) {
                // Leave max saved without another HTTP call.
                for ([_][]const u8{ "low", "high", "max" }) |level| {
                    const start = d.used;
                    try d.send("\x1b[Z");
                    try d.waitEffortIdle(start, "fixture-model", level, false);
                    try settingsColor(&d, start, level);
                }
            }
        } else if (std.mem.eql(u8, mode, "settings-pending-auth")) {
            try d.waitText(0, "/login");
            // A visible not-configured prompt precedes its settled idle frame:
            // settle it before capturing the offset this shortcut must follow.
            try d.waitIdle(0);
            var start = d.used;
            try d.send("\x1b[Z");
            // Cycling a pending preference may leave the bare prompt pixels
            // unchanged, and its async busy frame is not the result. Require a
            // settled idle operation, not an unchanged footer.
            try d.waitIdle(start);
            const pending = try d.screen();
            try check(std.mem.startsWith(u8, &pending.grid[pending.row], "> ") and !pending.visible("fixture-model"));
            start = d.used;
            try d.openAuth();
            start = d.used;
            try d.send("fixture-secret-never-log\r");
            try d.waitFrame(start, "Key saved locally");
            try check((try d.screen()).visible("Welcome to Thin"));
            try d.waitText(start, "Send a message to connect");
            try d.waitAuthSettlement(start, "fixture-model", "low");
            try settingsColor(&d, start, "low");
            start = d.used;
            try d.send("settings-task\r");
            try d.waitText(start, "settings-answer");
            try d.waitEffortIdle(start, "fixture-model", "low", true);
        } else if (!std.mem.eql(u8, mode, "settings-initial")) {
            const blocked = std.mem.eql(u8, mode, "settings-blocked-low") or std.mem.eql(u8, mode, "settings-unknown-low");
            const clamped = std.mem.startsWith(u8, mode, "settings-clamp-");
            const level = if (blocked) "low" else if (clamped or std.mem.startsWith(u8, mode, "settings-probe-")) mode[15..] else return error.UnknownSettingsMode;
            try settingsColor(&d, 0, level);
            if (clamped) {
                const configured = (try d.acknowledgedScreen(0)) orelse return error.MissingStartupFrame;
                try check(configured.visible("Welcome back"));
                try d.checkStartupFootprint(configured);
                try check(std.mem.indexOf(u8, d.output[0..d.used], "Saved thinking level adjusted") == null);
            }
            if (std.mem.eql(u8, mode, "settings-unknown-low")) try d.waitText(0, "Thinking setting not applied");
            if (blocked) {
                // A complete pending frame is not a settled operation: the
                // optional saved-level notice may still be rendered, so settle
                // the previous shortcut's operation before capturing "before".
                try d.waitIdle(0);
                const before = try d.screen();
                const start = d.used;
                try d.send("\x1b[Z");
                // The rejected shortcut adds a conversation warning, which may
                // move the composer. Require its fresh text and a complete idle
                // frame under the same interaction deadline.
                const warning = "No known thinking levels for this selection.";
                const until = now() + 10000;
                var settled = false;
                while (now() < until) {
                    try d.drain(20);
                    if (std.mem.indexOf(u8, d.output[start..d.used], warning)) |at| {
                        if (try d.acknowledgedScreen(start + at + warning.len)) |view| {
                            const composer = &view.grid[view.row];
                            if (idleLine(composer, d.project, d.columns)) {
                                settled = true;
                                break;
                            }
                        }
                    }
                    if (!d.owned) return error.EarlyExit;
                }
                if (!settled) return error.VisibleTextTimeout;
                const after = try d.screen();
                try check(composerKind(before, d.project, "fixture-model", level) == .normal);
                try check(std.mem.eql(u8, &before.grid[before.row], &after.grid[after.row]));
                try Driver.checkComposerTail(after);
                try check(after.row > 0);
                var warnings: usize = 0;
                for (after.grid[0 .. after.row - 1]) |line| {
                    if (std.mem.indexOf(u8, &line, warning) != null) warnings += 1;
                }
                try check(warnings == 1 and std.mem.indexOf(u8, &after.grid[after.row - 1], warning) == null);
                if (std.mem.indexOf(u8, d.output[start..d.used], "fixture-model") != null) {
                    try settingsColor(&d, start, level);
                } else {
                    // No new styled footer payload: the previously verified
                    // low color is retained, not silently replaced by another.
                    try settingsColor(&d, 0, level);
                }
            }
            const start = d.used;
            try d.send("settings-task\r");
            try d.waitText(start, "settings-answer");
            try d.waitIdle(start);
        }
        const final = try d.screen();
        try check(final.count(regular.prior) == 1);
        try Driver.checkComposerTail(final);
    } else if (std.mem.eql(u8, mode, "model-select-empty")) {
        const start = d.used;
        try d.send("/model fixture-next\r");
        try d.waitEffortIdle(start, "fixture-next", "low", false);
        const selected = try d.screen();
        try check(selected.visible("fixture-next") and !selected.visible("Model selection failed"));
    } else if (std.mem.eql(u8, mode, "model-select")) {
        var start = d.used;
        try d.send("selection-first\r");
        // Wait for the accepted receipt's cleared composer, not the pending
        // submit spinner: only after acceptance is the busy composer empty, so
        // the injected draft below cannot be appended to the submitted text.
        try waitAcceptedBusy(&d, start);
        // Acceptance alone does not prove the first HTTP body has been sent.
        try queuedFile(&d, a, project, "selection-request-started");
        // The first wire request is held by the fixture. A fresh complete
        // composer ACK proves the new level was applied while still running.
        start = d.used;
        try d.send("\x1b[Z");
        try selectionBusyFrame(&d, start, "minimal", "", false);
        start = d.used;
        try d.send("/model rejected-busy\r");
        try selectionBusyFrame(&d, start, "minimal", "/model rejected-busy", true);
        // Existing driver-to-server gate: never use an observation timer as
        // evidence of a UI action. The request remains held until this point.
        std.debug.print("SELECTION_GATE=release\n", .{});
        try d.waitText(start, "selection-answer-one");
        try d.waitIdle(start);
        // Busy special commands are rejected without destroying their draft.
        // The user explicitly clears it before opening a new local menu; it
        // must not silently become Steering or a second inference request.
        try queuedDraft(&d, a, "/model rejected-busy");
        start = d.used;
        try d.send("\x15/");
        try d.waitFrame(start, "/login");
        const commands = try d.screen();
        try check(commands.visible("/model") and commands.visible("/login"));
        try check(!commands.visible("Commands") and !commands.visible("Search> "));
        start = d.used;
        try d.send("\r");
        try d.waitFrame(start, "Search> ");
        start = d.used;
        try d.send("\x1b[B");
        try d.waitFrame(start, "Search> ");
        start = d.used;
        try d.send("\r");
        try d.waitEffortIdle(start, "fixture-next", "low", false);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "fixture-next") != null);
        // No global override exists: the selected profile's configured low is
        // now the default, not an obsolete project preference. ACK-safe redraws
        // may emit changed cells only; inspect the resulting idle screen. The
        // exact medium wire after ONE shortcut below proves low was applied.
        const selected_next = try d.screen();
        try check(selected_next.visible("fixture-next"));
        try check(!selected_next.visible("Search> "));
        try Driver.checkComposerTail(selected_next);
        start = d.used;
        try d.send("\x1b[Z"); // Selected profile low -> medium.
        // Require the acknowledged confirmation, then its automatic expiry.
        // Sparse redraws may leave the model prefix unchanged; inspect the
        // reconstructed fresh frame even if both ACKs arrive in one read.
        try d.waitEffortIdle(start, "fixture-next", "medium", false);
        // The flash may already have expired by the time the driver is
        // scheduled; inspect the exact fresh ACK that proved it was delivered.
        const medium_frame = d.effort_witness orelse return error.MissingEffortFrame;
        const medium_screen = try d.screens.allocator().create(regular.Screen);
        medium_screen.* = .{ .columns = d.columns };
        try medium_screen.replay(d.output[0..medium_frame.end]);
        try check(composerKind(medium_screen, d.project, "fixture-next", "medium") == .effort);
        // The transient effort confirmation then expires back to the ordinary
        // status. waitIdle rejects the flash until that transition occurs.
        try d.waitIdle(medium_frame.end);
        const expired_next = (try d.acknowledgedScreen(medium_frame.end)) orelse return error.MissingIdleFrame;
        try check(statusField(expired_next, "Thinking: ") == null);
        try checkPrompt(&d, expired_next, "fixture-next", .idle, "");
        start = d.used;
        try d.send("selection-second\r");
        try d.waitText(start, "selection-answer-two");
        try d.waitIdle(start);
        start = d.used;
        try d.send("/model\r");
        try d.waitFrame(start, "Search> ");
        start = d.used;
        try d.send("\x1b"); // Owned ambiguity timeout for standalone Escape.
        try d.waitIdle(start);
        start = d.used;
        try d.send("/model fixture-custom\r");
        try d.waitEffortIdle(start, "fixture-custom", "off", false);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "fixture-custom") != null);
        start = d.used;
        try d.send("\x1b[Z"); // Selected profile off -> minimal.
        try d.waitFrame(start, "\x1b[1m\x1b[38;5;116mfixture-custom" ++ reset_bold ++ "@");
        try d.waitEffortIdle(start, "fixture-custom", "minimal", false);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[38;5;116mThinking: minimal") != null);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "\x1b[38;5;116m>\x1b[0m") == null);
        start = d.used;
        try d.send("selection-third\r");
        try d.waitText(start, "selection-answer-three");
        try d.waitEffortIdle(start, "fixture-custom", "minimal", true);
        const final = try d.screen();
        try check(final.count("selection-answer-one") == 1 and final.count("selection-answer-two") == 1 and final.count("selection-answer-three") == 1);
        try check(final.count("selection-first") == 1 and final.count("selection-second") == 1 and final.count("selection-third") == 1);
        // Menu dispatch, explicit picker open, and direct selection each echo only the command name.
        try check(final.count("/model") == 3);
        try check(final.count("/model rejected-busy") == 0 and final.count("/model fixture-custom") == 0);
        try Driver.checkComposerTail(final);
    } else if (std.mem.eql(u8, mode, "log-failure")) {
        const start = d.used;
        try d.send("log-fixture-task\r");
        try d.waitText(start, "Record session journal");
        try d.waitText(start, "log-fixture-answer");
        try d.waitIdle(start);
        try d.send("\x04");
        try d.finish(0);
        const final = try d.screen();
        try check(final.count(regular.prior) == 1 and final.count("log-fixture-answer") == 1);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "Record session journal (.thin/sessions):") != null);
        return;
    } else if (std.mem.eql(u8, mode, "auto-tools")) {
        // 同一终端两轮写入均无需审批；只提交任务并等待执行结果。
        for ([_][]const u8{ "auto-one", "auto-two" }) |prompt| {
            const start = d.used;
            try d.send(prompt);
            try d.send("\r");
            try d.waitText(start, "fixture-answer");
            try d.waitIdle(start);
            try check(std.mem.indexOf(u8, d.output[start..d.used], "Allow once") == null);
        }
    } else if (std.mem.eql(u8, mode, "keyboard-history")) {
        for ([_][]const u8{ "history-one", "history-two" }, 1..) |message, number| {
            const start = d.used;
            try d.send(message);
            try d.send("\r");
            const answer = try std.fmt.allocPrint(a, "history-answer-{d}", .{number});
            try d.waitText(start, answer);
            try d.waitIdle(start);
        }
        const EditorCheck = struct {
            fn expect(driver: *Driver, keys: []const u8, expected: []const u8) !void {
                try driver.send(keys);
                try driver.quiet(120);
                const state = try driver.screen();
                const row = &state.grid[state.row];
                const p = promptParts(row, driver.project, driver.columns) orelse return error.EditorNotIdle;
                try check(std.mem.eql(u8, p.model, "fixture-model") and p.mode == .idle);
                // Recall can retain a preferred column inside the entry. Even
                // then the entire draft, not just a trimmed substring, must match.
                const start_col = p.editor;
                try check(state.col >= start_col and state.col <= start_col + expected.len);
                try check(exactDraft(state, p.editor, expected, state.col - start_col));
            }
        };
        try EditorCheck.expect(&d, "\x1b[A", "history-two");
        try EditorCheck.expect(&d, "\x1b[A", "history-one");
        try EditorCheck.expect(&d, "\x1b[B", "history-two");
        try EditorCheck.expect(&d, "\x1b[B", "");
        // Keep each navigation/edit transaction separately observable. The
        // input loop may stop consuming the current read after an ACK-owning
        // history transition, so batching unrelated actions would make the
        // fixture depend on kernel PTY read boundaries.
        try EditorCheck.expect(&d, "manual-draft", "manual-draft");
        try EditorCheck.expect(&d, "\x1b[A", "manual-draft");
        try EditorCheck.expect(&d, "\x1b[B", "manual-draft");
        try EditorCheck.expect(&d, "\x15", "");
        try EditorCheck.expect(&d, "\x1b[A", "history-two");
        // Recall preserves the preferred display column (zero here), so move
        // explicitly to the end before testing a manual edit of the entry.
        try EditorCheck.expect(&d, "\x1b[F", "history-two");
        try EditorCheck.expect(&d, "-edited", "history-two-edited");
        try EditorCheck.expect(&d, "\x1b[A", "history-two-edited");
        try EditorCheck.expect(&d, "\x1b[B", "history-two-edited");
        const start = d.used;
        try d.send("\x15esc-task\r");
        try queuedFile(&d, a, project, "keyboard-history-arrived");
        try d.waitBusy(start);
        try d.send("\x1b");
        try d.waitText(start, "Task canceled");
        try d.waitIdle(start);
        try EditorCheck.expect(&d, "\x1b[A\x1b[A\x1b[A", "history-one");
        const again = d.used;
        try d.send("\r");
        try d.waitText(again, "after-esc-answer");
        try d.waitIdle(again);
    } else if (std.mem.eql(u8, mode, "esc-cancel-tool")) {
        const start = d.used;
        try d.send("esc-tool-task\r");
        try d.waitRunningFrame(start, "sleep 30");
        try d.send("\x1b");
        try d.waitText(start, "Task canceled");
        try d.waitIdle(start);
        try check(std.mem.indexOf(u8, d.output[start..d.used], spinner_theme.warning ++ "Task canceled") != null);
        const settled = try d.screen();
        try check(settled.count("#01 ~ bash sleep 30") == 1);
        try check(std.mem.indexOf(u8, d.output[start..d.used], spinner_theme.muted ++ "–" ++ spinner_theme.tool_name ++ " bash ") != null);
        try Driver.checkSpacing(settled, "#01 ~ bash sleep 30", "Task canceled", 1);
        try Driver.checkSpacing(settled, "Task canceled", "tool call", 1);
        const again = d.used;
        try d.send("after-esc\r");
        try d.waitText(again, "after-esc-answer");
        try d.waitIdle(again);
    } else if (std.mem.eql(u8, mode, "cancel") or std.mem.eql(u8, mode, "term")) {
        // cancel / term：等待输入行模型流动色后的reset，证明任务已经启动。
        const start = d.used;
        try d.send("stall\r");
        try d.waitBusy(start);
        try d.quiet(250);

        if (std.mem.eql(u8, mode, "term")) {
            // term 模式：直接发送 SIGTERM，期望退出码 143（128 + 15）。
            try check(d.owned and kill(d.pid, @backingInt(c.SIG.TERM)) == 0);
            try d.finish(143);
            return;
        }

        // Ctrl-C only opens the safe-default confirmation. Selection must
        // receive a complete owned frame before an independent Enter acts.
        try queuedKey(&d, a, "\x03", &.{"> Continue"});
        try queuedKey(&d, a, "\x1b[C", &.{"> Stop task"});
        try d.send("\r");
        try d.waitText(start, "Task canceled");
        try d.waitIdle(start);

        // 取消后应能继续使用：再次提交 resume 并等待完成。
        const next = d.used;
        try d.send("resume\r");
        try d.waitText(next, "fixture-answer");
        try d.waitIdle(next);
    } else {
        // 默认（交互）模式：验证 Unicode 输出；缩放只更新尺寸并作废旧帧权限，
        // 新尺寸下的完整帧由一次真实编辑触发，不再有自动重绘。
        const start = d.used;
        try d.send("unicode\r");
        const reply_until = now() + 10000;
        try d.waitText(start, "世界");
        try d.waitIdleUntil(start, reply_until);
        try check(std.mem.indexOf(u8, d.output[start..d.used], "世界") != null);

        // 依次把列宽改为40/80/120。缩放本身不重绘、不强制移位到屏底、不回放旧画面：
        // 应用只接收新尺寸并作废旧帧权限；每次用一次真实编辑触发新尺寸下的完整帧，
        // 再用 Ctrl-U 清空并等待空输入行。字节级的无重绘/无回放与空闲静默由专用
        // resize 夹具核对，这里只验证应用仍能在新尺寸下完成帧。
        for ([_]u16{ 40, 80, 120 }) |width| {
            size.col = width;
            // IOCSWINSZ 设置窗口尺寸，内核会向前台进程组发送 SIGWINCH；此处只登记新尺寸。
            try check(posix_terminal.setSize(slave, &size) == 0);
            const edited = d.used;
            try d.send("x");
            try d.waitFrame(edited, "x");
            const cleared = d.used;
            try d.send("\x15");
            try d.waitIdleWidth(cleared, now() + 10000, width);
        }
    }

    const no_submit_exit = std.mem.eql(u8, mode, "exit-no-submit") or std.mem.eql(u8, mode, "exit-unconfigured") or std.mem.eql(u8, mode, "exit-batched");
    const before_exit = if (no_submit_exit) try d.screen() else null;
    if (before_exit) |before| {
        try d.checkStartupFootprint(before);
        try check(before.count(regular.prior) == 1);
    }
    // Remainder of the SAME read after Ctrl+D must not submit anything.
    const exit_start = d.used;
    if (std.mem.eql(u8, mode, "exit-batched")) {
        try d.send("\x04post-quit-must-not-submit\r");
    } else try d.send("\x04");
    try d.finish(0);
    if (std.mem.startsWith(u8, mode, "exit-")) {
        try check(std.mem.indexOf(u8, d.output[0..exit_start], "Balance:") == null);
        try check(std.mem.count(u8, d.output[exit_start..d.used], "Balance: unavailable") == 1);
    }
    if (before_exit) |before| {
        const final = try d.screen();
        try check(final.col == 0);
        const after = d.output[exit_start..d.used];
        const leave = "\x18\x1b[0m\x1b[?2004l\x1b[23;2t\x1b[?2026l\x1b[?25h";
        try check(std.mem.count(u8, d.output[0..d.used], "\x1b[22;2t") == 1);
        try check(std.mem.count(u8, after, "\x1b[23;2t") == 1);
        const leave_at = std.mem.lastIndexOf(u8, after, leave) orelse return error.MissingTerminalLeave;
        if (std.mem.eql(u8, mode, "exit-no-submit"))
            try check(std.mem.trimEnd(u8, &before.grid[before.row - 1], " ").len == 0);
        // The startup composer was actually displayed (checkStartupFootprint).
        // The report follows (never replaces) the composer; the shell follows it.
        try check(final.row == before.row + 4 and final.history_len == before.history_len);
        try check(std.mem.eql(u8, std.mem.trimEnd(u8, &final.grid[before.row + 2], " "), "Balance: unavailable"));
        for (0..before.history_len) |i| try check(std.mem.eql(u8, &final.history[i], &before.history[i]));
        for (0..before.rows) |i| if (i != before.row + 2) try check(std.mem.eql(u8, &final.grid[i], &before.grid[i]));
        try check(final.count(regular.prior) == 1);
        try check(final.count("Directory:") == 0 and final.count("Time:") == 0 and final.count("Session ID:") == 0);
        const tail = after[leave_at + leave.len ..];
        var rows = std.mem.splitScalar(u8, tail, '\n');
        for ([_][]const u8{ "", "\x1b[K", "\x1b[K" ++ spinner_theme.muted ++ "Balance: unavailable" ++ spinner_theme.reset, "\x1b[K", "\x1b[K" }) |expected| {
            try check(std.mem.eql(u8, std.mem.trimEnd(u8, rows.next() orelse return error.MissingExitRow, "\r"), expected));
        }
        try check(rows.next() == null);
        try final.replay("SHELL-NEXT-MARKER");
        try check(std.mem.eql(u8, std.mem.trimEnd(u8, &final.grid[before.row + 4], " "), "SHELL-NEXT-MARKER"));
    }
    if (std.mem.eql(u8, mode, "date") or std.mem.eql(u8, mode, "log-idle") or std.mem.eql(u8, mode, "regular-two")) {
        const final = try d.screen();
        try check(final.count(regular.prior) == 1);
        if (std.mem.eql(u8, mode, "date")) try check(final.count("date-completed") == 1);
        if (std.mem.eql(u8, mode, "regular-two")) {
            try check(final.count("regular-answer-one") == 1 and final.count("regular-answer-two") == 1);
            try check(!final.visible("regular-answer-one")); // Actually reached scrollback.
        }
    }
}

// Concrete entrypoints exported to the standalone dispatcher/build root.
pub fn testQueuedSteer(init: std.process.Init) !void {
    try main(init);
}
pub fn testQueuedWithdraw(init: std.process.Init) !void {
    try main(init);
}
pub fn testQueuedCancel(init: std.process.Init) !void {
    try main(init);
}
pub fn testQueuedNatural(init: std.process.Init) !void {
    try main(init);
}
