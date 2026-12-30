//! 中文说明：终端输入解析。把原始字节流（UTF-8、控制字符、ESC 序列、bracketed paste）
//! 转换为 Event，并提供带 UTF-8 字形簇与粘贴折叠边界的编辑器 Editor。

const std = @import("std");
const text = @import("text.zig");

/// 解析器输出的键盘 / 控制事件。粘贴文本的 enter、cancel 等不会被当作按键处理。
pub const Event = union(enum) {
    /// 文本内容（合法 UTF-8）；pasted 表示来自 bracketed paste。
    text: struct { value: []const u8, pasted: bool },
    enter,
    follow_up,
    paste_start,
    invalid_input, // A byte/sequence was discarded rather than stored in the editor.
    backspace,
    delete,
    left,
    right,
    cursor_left,
    cursor_right,
    word_left,
    word_right,
    home,
    end,
    clear,
    kill_start,
    kill_end,
    kill_word,
    cancel,
    quit,
    up,
    down,
    page_up,
    page_down,
    /// Kept separate from text so completion cannot mistake a paste for Tab.
    tab,
    toggle_reasoning,
    toggle_todos,
    history_search,
    cycle_effort,
    escape,
};

pub const Mouse = struct {
    button: u8,
    column: u16,
    row: u16,
    release: bool,

    fn parse(sequence: []const u8) ?Mouse {
        var fields = std.mem.splitScalar(u8, sequence[3 .. sequence.len - 1], ';');
        const button = std.fmt.parseInt(u8, fields.next() orelse return null, 10) catch return null;
        const column = std.fmt.parseInt(u16, fields.next() orelse return null, 10) catch return null;
        const row = std.fmt.parseInt(u16, fields.next() orelse return null, 10) catch return null;
        if (column == 0 or row == 0 or fields.next() != null) return null;
        return .{ .button = button, .column = column, .row = row, .release = sequence[sequence.len - 1] == 'm' };
    }
};

/// 事件接收端。用函数指针回调代替泛型，便于在测试中替换。
pub const Sink = struct {
    /// 回调的上下文指针。
    context: *anyopaque,
    /// 实际处理事件的函数。
    emit_fn: *const fn (*anyopaque, Event) anyerror!void,
    mouse_fn: ?*const fn (*anyopaque, Mouse) void = null,
    consume_cpr_fn: ?*const fn (*anyopaque, []const u8) bool = null,

    fn emit(self: Sink, event: Event) !void {
        try self.emit_fn(self.context, event);
    }
};

/// 增量式输入解析器。每次 feed 可以只给一个字节，状态跨调用保留，因此能正确处理被拆分的 UTF-8 与 ESC 序列。
pub const Parser = struct {
    /// ESC 序列缓冲区（包含 ESC 本身），最长 32 字节。
    escape: [32]u8 = undefined,
    /// 0 表示不在 ESC 序列中；非 0 表示已收集的字节数。
    escape_len: usize = 0,
    /// Provenance belongs to the sequence, not the current read. A paste-tail
    /// Escape must not become a fresh key when feed resets batch_paste.
    escape_paste: bool = false,
    /// 多字节 UTF-8 字符的临时缓冲。
    utf8: [4]u8 = undefined,
    /// 已收集的字节数；0 表示没有未完成的字符。
    utf8_len: usize = 0,
    /// 当前字符所需的总字节数。
    utf8_need: usize = 0,
    /// A scalar starting after the paste terminator belongs to that read, even if split.
    utf8_batch_paste: bool = false,
    /// 是否处于 bracketed paste（ESC[200~ 与 ESC[201~ 之间）。
    pasted: bool = false,
    /// 上一个字节是否为 CR，用于把 CRLF 折叠为一次换行。
    pasted_cr: bool = false,
    paste_id: u64 = 0,

    // No private bytes survive an owner reset: only progress in an ASCII marker.
    drain: ?Drain = null,

    /// Secret parsing rejects bytes that the normal editor would silently discard.
    secret: bool = false,
    stop_feed: bool = false,
    /// After adopting a command suggestion this read can still edit the draft.
    edits_only: bool = false,
    escape_edits_only: bool = false,
    /// Only true during dispatch of an isolated CR, never a partial sequence's continuation.
    standalone_enter: bool = false,
    secret_paste: bool = false,
    secret_batch_paste: bool = false,
    /// A terminator cannot smuggle a submit in the remainder of the same read.
    batch_paste: bool = false,

    const open_marker = "\x1b[200~";
    const close_marker = "\x1b[201~";
    const Drain = struct { phase: enum { maybe_open, maybe_close, payload }, matched: usize };

    /// Wipe scratch and discard the remainder of the current read on a mode change.
    pub fn secretMode(self: *Parser, enabled: bool) void {
        std.crypto.secureZero(u8, &self.escape);
        std.crypto.secureZero(u8, &self.utf8);
        self.escape_len = 0;
        self.escape_paste = false;
        self.escape_edits_only = false;
        self.utf8_len = 0;
        self.utf8_need = 0;
        self.utf8_batch_paste = false;
        self.pasted = false;
        self.pasted_cr = false;
        self.secret_paste = false;
        self.secret_batch_paste = false;
        self.batch_paste = false;
        self.secret = enabled;
        self.stop_feed = true;
    }

    /// The owner may close private entry between reads. Preserve only framing
    /// provenance, never buffered input. A partial marker can still complete;
    /// it cannot expire into a fresh Esc that unlocks the normal composer.
    pub fn quarantineSecret(self: *Parser) void {
        const pasted = self.pasted;
        const prefix = self.escape[0..self.escape_len];
        const marker: []const u8 = if (std.mem.startsWith(u8, "\x1b[200~", prefix)) "\x1b[200~" else if (std.mem.startsWith(u8, "\x1b[201~", prefix)) "\x1b[201~" else "";
        const n = @min(prefix.len, marker.len);
        self.secretMode(true);
        self.pasted = pasted;
        self.batch_paste = true;
        self.secret_batch_paste = true;
        @memcpy(self.escape[0..n], marker[0..n]);
        self.escape_len = n;
        self.escape_paste = n != 0;
    }

    /// Preserve an active paste or a possible old marker across an owner change.
    /// Unlike OAuth quarantine this ends automatically after the terminator read.
    pub fn abandonPaste(self: *Parser) void {
        if (self.drain != null) return;
        const prefix = self.escape[0..self.escape_len];
        const opening = prefix.len < open_marker.len and std.mem.startsWith(u8, open_marker, prefix);
        const closing = prefix.len < close_marker.len and std.mem.startsWith(u8, close_marker, prefix);
        if (!self.pasted and (prefix.len == 0 or (!opening and !closing))) return;
        self.drain = .{
            .phase = if (self.pasted) .payload else if (opening) .maybe_open else .maybe_close,
            .matched = if (self.pasted and !closing) 0 else prefix.len,
        };
        self.secretMode(self.secret);
    }

    /// Scan only framing. Never dispatch payload/keys, including after a close
    /// in this read. A pre-switch ambiguous ESC that isn't a marker costs at
    /// most its continuation read; it cannot synthesize Escape or a submit.
    fn drainByte(self: *Parser, b: u8) void {
        const d = &self.drain.?;
        if (d.phase == .maybe_open and d.matched == 4 and b == '1') d.phase = .maybe_close;
        const marker = if (d.phase == .maybe_open) open_marker else close_marker;
        if (b == marker[d.matched]) {
            d.matched += 1;
            if (d.matched != marker.len) return;
            if (d.phase == .maybe_open) {
                d.* = .{ .phase = .payload, .matched = 0 };
                return;
            }
        } else if (d.phase == .payload or b == '\x1b') {
            if (d.phase != .payload) d.phase = .maybe_open;
            d.matched = @intFromBool(b == '\x1b');
            return;
        }
        self.drain = null;
        self.stop_feed = true;
    }

    fn invalid(self: *Parser, sink: Sink) !void {
        if (self.secret) {
            try sink.emit(.{ .text = .{ .value = "\x00", .pasted = self.pasted } });
        } else try sink.emit(.invalid_input);
    }

    fn finishScalar(self: *Parser, sink: Sink, valid_length: bool) !void {
        const scalar = self.utf8[0..self.utf8_len];
        self.utf8_len = 0;
        const batch = self.batch_paste;
        self.batch_paste = batch or self.utf8_batch_paste;
        defer self.batch_paste = batch;
        if (!valid_length or !std.unicode.utf8ValidateSlice(scalar)) return self.invalid(sink);
        try sink.emit(.{ .text = .{ .value = scalar, .pasted = self.pasted } });
    }

    /// UI-owned ambiguity timeout for a standalone Escape, including canceling
    /// secret entry. Partial CSI and pasted/batch-tail escapes never navigate.
    pub fn expireEscape(self: *Parser, sink: Sink) !void {
        // Inside a paste this may still be a delayed/split framing marker.
        if (self.escape_len != 1 or self.pasted) return;
        const tainted = self.escape_paste or self.escape_edits_only or (self.secret and self.secret_batch_paste);
        self.escape_len = 0;
        self.escape_paste = false;
        std.crypto.secureZero(u8, &self.escape);
        // Consume rejected escapes, rather than letting a later read revive one.
        if (!tainted) try sink.emit(.escape);
    }

    /// 逐字节解析输入。
    pub fn feed(self: *Parser, bytes: []const u8, sink: Sink) !void {
        self.stop_feed = false;
        defer self.edits_only = false;
        self.standalone_enter = std.mem.eql(u8, bytes, "\r") and !self.pasted and self.escape_len == 0 and self.utf8_len == 0 and self.drain == null;
        defer self.standalone_enter = false;
        self.secret_batch_paste = self.secret and self.pasted;
        self.batch_paste = self.pasted;
        for (bytes) |value| {
            if (self.drain != null) {
                self.drainByte(value);
            } else if (self.stop_feed) {
                // Discard keys after the owner boundary, but never discard paste
                // provenance. The opening marker or its payload can cross reads.
                if (!self.pasted and value == 0x1b) self.drain = .{ .phase = .maybe_open, .matched = 1 };
            } else try self.byte(value, sink);
        }
    }

    /// 状态机核心，按顺序处理：ESC 序列 -> UTF-8 续字节 -> 粘贴模式 -> 普通按键。
    fn byte(self: *Parser, b: u8, sink: Sink) !void {
        // CRLF folding requires adjacent bytes, including across feed calls.
        // ESC/UTF-8 early returns must also break adjacency; a CR below sets it again.
        if (b != '\n') self.pasted_cr = false;
        // 中文：状态一，正在收集 ESC 序列。
        if (self.escape_len != 0) {
            // A split shortcut inherits the read in which its ESC began, but
            // a subsequent independent key in this read does not.
            const edits_only = self.edits_only;
            self.edits_only = edits_only or self.escape_edits_only;
            defer self.edits_only = edits_only;
            // 序列中途的 Ctrl-C / Ctrl-D 交给当前输入界面处理；粘贴中则忽略。
            if (!self.pasted and (b == 3 or b == 4)) {
                self.escape_len = 0;
                const from_paste = self.escape_paste;
                self.escape_paste = false;
                if (from_paste) return self.invalid(sink);
                // Keep the control key's normal action, but record that the
                // interrupted sequence did not survive in the command draft.
                if (!self.secret) try self.invalid(sink);
                return sink.emit(if (b == 3) .cancel else .quit);
            }

            // 中文：序列超长则丢弃，防止缓冲区溢出。
            if (self.escape_len == self.escape.len) {
                self.escape_len = 0;
                self.escape_paste = false;
                return self.invalid(sink);
            }
            self.escape[self.escape_len] = b;
            self.escape_len += 1;

            const seq = self.escape[0..self.escape_len];

            // 中文：ESC[（CSI）或 ESC O（SS3）之后继续收集，等待终结字节。
            if (self.escape_len == 2 and (b == '[' or b == 'O')) return;
            // 中文：参数字节（0x30-0x3f）之后仍未结束，继续收集。
            if (self.escape_len > 2 and b >= 0x30 and b <= 0x3f) return;

            // 中文：遇到终结字节后，无论是否匹配，返回前都重置为非序列状态。
            defer {
                self.escape_len = 0;
                self.escape_paste = false;
            }

            // 中文：bracketed paste 的开始 / 结束标记。
            // 中文：粘贴结束时同时清除 pasted_cr，避免跨粘贴影响 CRLF 判断。
            if (std.mem.eql(u8, seq, open_marker)) {
                if (self.pasted) try self.invalid(sink);
                self.paste_id +%= 1;
                self.pasted = true;
                self.batch_paste = true;
                if (self.secret) {
                    self.secret_paste = true;
                    self.secret_batch_paste = true;
                }
                return sink.emit(.paste_start);
            }
            if (std.mem.eql(u8, seq, close_marker)) {
                if (!self.pasted) try self.invalid(sink);
                self.pasted = false;
                self.pasted_cr = false;
                return;
            }

            // Recognize framing above even when split across reads. All other
            // paste-origin sequences remain data, never navigation or approvals.
            if (self.pasted or self.escape_paste) return self.invalid(sink);
            if ((b == 'M' or b == 'm') and std.mem.startsWith(u8, seq, "\x1b[<")) {
                if (!self.secret and !self.edits_only) {
                    if (sink.mouse_fn) |mouse| mouse(sink.context, Mouse.parse(seq) orelse return);
                }
                return;
            }
            // Focus reports from a terminal or multiplexer are not edits.
            if (std.mem.eql(u8, seq, "\x1b[I") or std.mem.eql(u8, seq, "\x1b[O")) return;
            if (!self.secret and b == 'R') {
                if (sink.consume_cpr_fn) |consume| if (consume(sink.context, seq)) return;
            }

            // 中文：常见光标与编辑键映射，同时兼容 SS3 与 CSI 两种编码。
            const keys = .{
                .{ "\x1bOH", Event.home },            .{ "\x1bOF", Event.end },
                .{ "\x1bOA", Event.up },              .{ "\x1bOB", Event.down },
                .{ "\x1bOC", Event.right },           .{ "\x1bOD", Event.left },
                .{ "\x1b[D", Event.left },            .{ "\x1b[C", Event.right },
                .{ "\x1b[A", Event.up },              .{ "\x1b[B", Event.down },
                .{ "\x1b[H", Event.home },            .{ "\x1b[F", Event.end },
                .{ "\x1b[1~", Event.home },           .{ "\x1b[4~", Event.end },
                .{ "\x1b[3~", Event.delete },         .{ "\x1b[5~", Event.page_up },
                .{ "\x1b[6~", Event.page_down },      .{ "\x1b[Z", Event.cycle_effort },
                .{ "\x1b[1;2Z", Event.cycle_effort }, .{ "\x1b[9;2u", Event.cycle_effort },
                .{ "\x1b[1;5D", Event.word_left },    .{ "\x1b[1;5C", Event.word_right },
                .{ "\x1b[1;3D", Event.word_left },    .{ "\x1b[1;3C", Event.word_right },
                .{ "\x1b[5D", Event.word_left },      .{ "\x1b[5C", Event.word_right },
                .{ "\x1bb", Event.word_left },        .{ "\x1bB", Event.word_left },
                .{ "\x1bf", Event.word_right },       .{ "\x1bF", Event.word_right },
                .{ "\x1b[98;3u", Event.word_left },   .{ "\x1b[102;3u", Event.word_right },
                .{ "\x1b[98;5u", Event.cursor_left }, .{ "\x1b[102;5u", Event.cursor_right },
                .{ "\x1b\x7f", Event.kill_word },
            };
            inline for (keys) |key| if (std.mem.eql(u8, seq, key[0])) {
                if (self.secret and key[1] == .cycle_effort) return;
                try sink.emit(key[1]);
                return;
            };

            // Alt+Enter is a distinct intent, never text or a secret submission.
            if (std.mem.eql(u8, seq, "\x1b\r") or std.mem.eql(u8, seq, "\x1b\n") or
                std.mem.eql(u8, seq, "\x1b[13;3u"))
            {
                // The terminator completed this key. Its callback may inspect
                // framing synchronously; no partial escape belongs to it.
                self.escape_len = 0;
                if (!self.secret) try sink.emit(.follow_up);
            } else try self.invalid(sink);
            return;
        }

        // 中文：ESC 开始一个新序列，并丢弃尚未完成的 UTF-8 字符。
        if (b == 0x1b) {
            if (self.utf8_len != 0) try self.finishScalar(sink, false);
            self.escape[0] = b;
            self.escape_len = 1;
            self.escape_edits_only = self.edits_only;
            self.escape_paste = self.pasted or self.batch_paste or (self.secret and self.secret_batch_paste);
            return;
        }

        // 中文：状态二，正在收集多字节 UTF-8 字符。
        if (self.utf8_len > 0) {
            // 中文：不是续字节说明前一字符被截断，丢弃残缺部分，并把当前字节作为新输入重新处理。
            if (b & 0xc0 != 0x80) {
                try self.finishScalar(sink, false);
                return self.byte(b, sink);
            }

            self.utf8[self.utf8_len] = b;
            self.utf8_len += 1;

            // 中文：收齐后整体校验 UTF-8，非法序列被静默丢弃。
            if (self.utf8_len == self.utf8_need) try self.finishScalar(sink, true);
            return;
        }

        // 中文：多字节字符的首字节，记录所需长度；非法首字节直接忽略。
        if (b >= 0x80) {
            self.utf8_need = std.unicode.utf8ByteSequenceLength(b) catch return self.invalid(sink);
            self.utf8[0] = b;
            self.utf8_batch_paste = self.batch_paste;
            self.utf8_len = 1;
            return;
        }

        // 中文：状态三，粘贴模式。CR、LF、CRLF 都转为换行，其他控制字符丢弃，仅保留 Tab。
        if (self.pasted) {
            // 中文：CRLF 中的 LF 在 CR 时已输出过换行，这里跳过。
            if (b == '\n' and self.pasted_cr) {
                self.pasted_cr = false;
                return;
            }

            self.pasted_cr = b == '\r';
            if (b == '\r' or b == '\n') return sink.emit(.{ .text = .{ .value = "\n", .pasted = true } });
            if (b < 0x20 and b != '\t' or b == 0x7f) return self.invalid(sink);
        } else switch (b) {
            3 => return sink.emit(.cancel),
            4 => return sink.emit(.quit),
            13 => return sink.emit(if (self.secret and self.secret_batch_paste) .{ .text = .{ .value = "\n", .pasted = true } } else .enter),
            10 => return sink.emit(.{ .text = .{ .value = "\n", .pasted = false } }),
            8, 127 => return sink.emit(.backspace),
            1 => return sink.emit(.home),
            2 => return sink.emit(.cursor_left),
            5 => return sink.emit(.end),
            6 => return sink.emit(.cursor_right),
            21 => return sink.emit(.kill_start),
            11 => return sink.emit(.kill_end),
            23 => return sink.emit(.kill_word),
            16 => return sink.emit(.history_search),
            18 => return sink.emit(.toggle_reasoning),
            20 => return sink.emit(.toggle_todos),
            9 => return sink.emit(if (self.secret) .{ .text = .{ .value = "\t", .pasted = false } } else .tab),
            // 中文：未映射的其他控制字符直接忽略。
            else => if (b < 0x20) return self.invalid(sink),
        }

        // 中文：状态四的普通字符输出（可打印字符，或粘贴中允许的字符）。
        const one = [_]u8{b};
        try sink.emit(.{ .text = .{ .value = &one, .pasted = self.pasted } });
    }
};
/// Dedicated fixed-capacity secret storage. Never allocate or copy into the editor.
/// Invalid input is latched until explicit clear/cancel; a truncated key cannot save.
pub const SecretInput = BoundedSecretInput(16384);

pub fn BoundedSecretInput(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = @splat(0),
        len: usize = 0,
        failed: bool = false,

        pub fn wipe(self: *Self) void {
            std.crypto.secureZero(u8, &self.bytes);
            self.len = 0;
            self.failed = false;
        }

        pub fn deinit(self: *Self) void {
            self.wipe();
        }

        pub fn reject(self: *Self) void {
            self.wipe();
            self.failed = true;
        }

        pub fn insert(self: *Self, data: []const u8) void {
            if (self.failed) return;
            if (data.len > self.bytes.len - self.len) return self.reject();
            // API keys are printable ASCII without whitespace or control characters.
            for (data) |b| if (b < 0x21 or b > 0x7e) return self.reject();
            @memcpy(self.bytes[self.len..][0..data.len], data);
            self.len += data.len;
        }

        pub fn erase(self: *Self) void {
            if (self.len == 0) return;
            self.len -= 1;
            std.crypto.secureZero(u8, self.bytes[self.len..][0..1]);
        }

        pub fn value(self: *const Self) ?[]const u8 {
            return if (self.failed or self.len == 0) null else self.bytes[0..self.len];
        }
    };
}

/// Raw UTF-8 draft and raw byte cursor. Only explicit bracketed pastes own folds.
pub const Editor = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    folds: std.ArrayList(Fold) = .empty,
    paste_number: usize = 0,
    paste: ?Paste = null,
    // Terminal ownership is independent from whether this editor folds text
    // (command mode doesn't). Travels with a parked draft, not the Ui slot.
    terminal_paste_id: ?u64 = null,
    // A discarded control/invalid byte makes this draft unsuitable as a
    // command, even if the visible bytes look valid. Travels with parked drafts.
    paste_lossy: bool = false,

    const Fold = struct {
        start: usize,
        end: usize,
        number: usize,
        lines: usize,

        fn label(f: Fold, buf: *[80]u8) []const u8 {
            return std.fmt.bufPrint(buf, "[paste #{d} +{d} line{s}]", .{ f.number, f.lines, if (f.lines == 1) "" else "s" }) catch unreachable;
        }
    };
    const Paste = struct { start: usize, end: usize, index: usize, lfs: usize = 0 };

    pub fn deinit(self: *Editor) void {
        self.folds.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
    }

    pub fn clear(self: *Editor) void {
        // Some draft replacements reserve raw capacity before clearing.
        self.bytes.clearRetainingCapacity();
        self.folds.clearAndFree(self.allocator);
        self.cursor = 0;
        self.endPaste();
        self.paste_number = 0;
        self.paste_lossy = false;
    }

    /// First fold whose start is at or beyond this cursor (folds never overlap).
    fn boundary(self: *const Editor, pos: usize) usize {
        var lo: usize = 0;
        var hi = self.folds.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.folds.items[mid].start < pos) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn insertRaw(self: *Editor, value: []const u8, suffix: usize) !void {
        try self.bytes.insertSlice(self.allocator, self.cursor, value);
        self.cursor += value.len;
        for (self.folds.items[suffix..]) |*f| {
            f.start += value.len;
            f.end += value.len;
        }
    }

    pub fn insert(self: *Editor, value: []const u8) !bool {
        try self.insertRaw(value, self.boundary(self.cursor));
        self.paste = null;
        return true;
    }

    pub fn endPaste(self: *Editor) void {
        self.paste = null;
        self.terminal_paste_id = null;
    }

    pub fn beginPaste(self: *Editor) void {
        self.paste = .{ .start = self.cursor, .end = self.cursor, .index = self.boundary(self.cursor) };
    }

    pub fn insertPasted(self: *Editor, value: []const u8) !bool {
        const p = if (self.paste) |*active| active else return self.insert(value);
        if (p.end != self.cursor) return self.insert(value);
        if (value.len == 0) return true;
        const new_lfs = std.mem.countScalar(u8, value, '\n');
        const first_fold = p.lfs == 0 and new_lfs != 0;
        // Reserve metadata before touching the draft; no fallible step after insertRaw.
        if (first_fold) try self.folds.ensureUnusedCapacity(self.allocator, 1);
        try self.insertRaw(value, p.index + @intFromBool(p.lfs != 0));
        p.end = self.cursor;
        p.lfs += new_lfs;
        if (p.lfs != 0) {
            if (first_fold) self.paste_number += 1;
            const f = Fold{ .start = p.start, .end = p.end, .number = self.paste_number, .lines = p.lfs + @intFromBool(value[value.len - 1] != '\n') };
            if (first_fold) self.folds.insertAssumeCapacity(p.index, f) else self.folds.items[p.index] = f;
        }
        return true;
    }

    /// Borrows raw bytes if there is nothing to fold; otherwise uses the caller's arena.
    pub fn displayText(self: *const Editor, a: std.mem.Allocator) ![]const u8 {
        if (self.folds.items.len == 0) return self.bytes.items;
        const out = try a.alloc(u8, self.displayOffset(self.bytes.items.len));
        var raw: usize = 0;
        var dst: usize = 0;
        for (self.folds.items) |f| {
            const plain = self.bytes.items[raw..f.start];
            @memcpy(out[dst..][0..plain.len], plain);
            dst += plain.len;
            var buf: [80]u8 = undefined;
            const tag = f.label(&buf);
            @memcpy(out[dst..][0..tag.len], tag);
            dst += tag.len;
            raw = f.end;
        }
        @memcpy(out[dst..], self.bytes.items[raw..]);
        return out;
    }

    fn mapOffset(self: *const Editor, offset: usize, comptime to_raw: bool) usize {
        var raw: usize = 0;
        var shown: usize = 0;
        for (self.folds.items) |f| {
            shown += f.start - raw;
            var buf: [80]u8 = undefined;
            const width = f.label(&buf).len;
            const begin = if (to_raw) shown else f.start;
            const end = if (to_raw) shown + width else f.end;
            const dest = if (to_raw) f.start else shown;
            if (offset <= begin) return dest - (begin - offset);
            if (offset < end) return if (offset - begin <= end - offset) dest else if (to_raw) f.end else shown + width;
            raw = f.end;
            shown += width;
        }
        const tail = self.bytes.items.len - raw;
        return if (to_raw) raw + @min(tail, offset - shown) else shown + @min(tail, offset - raw);
    }

    pub fn displayOffset(self: *const Editor, raw: usize) usize {
        return self.mapOffset(raw, false);
    }

    pub fn rawOffset(self: *const Editor, display: usize) usize {
        return self.mapOffset(display, true);
    }

    /// Segment raw text at fold edges even if a neighboring combining mark or ZWJ
    /// would form a cluster across that edge. Never scan the hidden paste body.
    fn leftTarget(self: *const Editor, word: bool) usize {
        const i = self.boundary(self.cursor);
        const prior = if (i == 0) null else self.folds.items[i - 1];
        const begin = if (prior) |f| f.end else 0;
        var target = if (prior) |f| f.start else 0;
        var pos = begin;
        var space = true;
        while (pos < self.cursor) {
            const next_space = std.ascii.isWhitespace(self.bytes.items[pos]);
            if (!word or (space and !next_space)) target = pos;
            space = next_space;
            pos = text.nextCluster(self.bytes.items[0..self.cursor], pos, 0).end;
        }
        return target;
    }

    fn rightTarget(self: *const Editor, word: bool) usize {
        const i = self.boundary(self.cursor);
        const next = if (i == self.folds.items.len) null else self.folds.items[i];
        const end = if (next) |f| f.start else self.bytes.items.len;
        var pos = self.cursor;
        var in_word = false;
        while (pos < end) {
            const space = std.ascii.isWhitespace(self.bytes.items[pos]);
            if (in_word and space) break;
            in_word = !space;
            pos = text.nextCluster(self.bytes.items[0..end], pos, 0).end;
            if (!word) return pos;
        }
        if (!in_word) if (next) |f| return f.end;
        return pos;
    }

    pub fn left(self: *Editor) void {
        self.paste = null;
        self.cursor = self.leftTarget(false);
    }

    pub fn right(self: *Editor) void {
        self.paste = null;
        self.cursor = self.rightTarget(false);
    }

    pub fn wordLeft(self: *Editor) void {
        self.paste = null;
        self.cursor = self.leftTarget(true);
    }

    pub fn wordRight(self: *Editor) void {
        self.paste = null;
        self.cursor = self.rightTarget(true);
    }

    /// Both endpoints are visible positions, so any intervening folds are removed whole.
    fn erase(self: *Editor, start: usize, end: usize) void {
        self.paste = null;
        if (start == end) return;
        const first = self.boundary(start);
        const after = self.boundary(end);
        self.folds.replaceRangeAssumeCapacity(first, after - first, &.{});
        for (self.folds.items[first..]) |*f| {
            f.start -= end - start;
            f.end -= end - start;
        }
        self.bytes.replaceRangeAssumeCapacity(start, end - start, "");
        self.cursor = start;
    }

    pub fn killStart(self: *Editor) void {
        self.erase(0, self.cursor);
    }

    pub fn killEnd(self: *Editor) void {
        self.erase(self.cursor, self.bytes.items.len);
    }

    pub fn killWord(self: *Editor) void {
        self.erase(self.leftTarget(true), self.cursor);
    }

    pub fn delete(self: *Editor) void {
        self.erase(self.cursor, self.rightTarget(false));
    }

    pub fn backspace(self: *Editor) void {
        self.erase(self.leftTarget(false), self.cursor);
    }
};
