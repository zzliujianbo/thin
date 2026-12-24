//! Bounded child display data only. Never expose prompts, raw tool envelopes,
//! file contents, or control sequences through the activity snapshot.
const std = @import("std");
const status = @import("../core/subagent_status.zig");
const Text = status.Text;
const Guard = @import("background_service.zig").SecretGuard;
const Execution = @import("../core/tool_execution.zig").Execution;
const presentation = @import("../presentation/tools.zig");
const clean = @import("../util/display_text.zig");

pub fn sensitive(guard: Guard, raw: []const u8) bool {
    if (guard.contains_fn(guard.context, raw)) return true;
    for ([_][]const u8{ "Bearer ", "Authorization:", "api_key=", "api-key:", "password=", "token=", "-----BEGIN ", "sk-proj-", "sk-or-" }) |marker| {
        if (std.ascii.findIgnoreCase(raw, marker) != null) return true;
    }
    return false;
}

pub fn line(guard: Guard, raw: []const u8) Text {
    if (sensitive(guard, raw)) return .{};
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var result: Text = .{};
    var i: usize = 0;
    while (i < trimmed.len) {
        const rune = clean.decode(trimmed, i);
        i = rune.end;
        const cp = if (clean.isWhitespace(rune.cp)) ' ' else clean.displayCodepoint(rune.cp);
        if (cp == ' ' and result.len != 0 and result.bytes[result.len - 1] == ' ') continue;
        var bytes: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &bytes) catch return .{};
        if (result.len + n + "…".len > result.bytes.len) {
            @memcpy(result.bytes[result.len..][0.."…".len], "…");
            result.len += "…".len;
            break;
        }
        @memcpy(result.bytes[result.len..][0..n], bytes[0..n]);
        result.len += n;
    }
    return if (sensitive(guard, result.slice())) .{} else result;
}

// Keep only a UTF-8 suffix while streaming. A detected credential retires
// the whole preview for this phase, including its later chunks.
pub const Stream = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    thinking: bool = false,
    hidden: bool = false,
    pub fn append(self: *Stream, guard: Guard, thinking: bool, bytes: []const u8) Text {
        if (thinking != self.thinking) self.* = .{ .thinking = thinking };
        if (self.hidden) return .{};
        if (self.len == 0) {
            // Inspect the start of the original message, even if a whole
            // structured report arrived in a single oversized chunk.
            const first = std.mem.trimStart(u8, bytes, " \r\n\t");
            if (first.len == 0) return .{};
            if (first[0] == '{') return self.hide();
        }
        // Screen overlapping windows before evicting bytes. A split secret
        // or header must not disappear just because the next delta is large.
        var rest = bytes;
        while (rest.len > 0) {
            const take = @min(self.buf.len / 2, rest.len);
            const drop = (self.len + take) -| self.buf.len;
            if (drop != 0) {
                // A credential can be longer than the preview buffer. Never
                // discard the beginning of an unresolved credential prefix.
                if (guard.stream_prefix_fn) |prefix| {
                    if (prefix(guard.context, self.buf[0..self.len]) < drop) return self.hide();
                }
                std.mem.copyForwards(u8, self.buf[0 .. self.len - drop], self.buf[drop..self.len]);
                self.len -= drop;
            }
            @memcpy(self.buf[self.len..][0..take], rest[0..take]);
            self.len += take;
            rest = rest[take..];
            if (sensitive(guard, self.buf[0..self.len])) return self.hide();
        }
        const full = self.buf[0..self.len];
        const end = if (guard.stream_prefix_fn) |prefix| prefix(guard.context, full) else full.len;
        const preview_bytes = 480;
        var start = end -| preview_bytes;
        while (start < end and full[start] & 0xc0 == 0x80) start += 1;
        if (start == 0) return line(guard, full[0..end]);
        // Mark a clipped beginning so the panel can skip the first partial sentence.
        var marked: [preview_bytes + "…".len]u8 = undefined;
        const suffix = std.fmt.bufPrint(&marked, "…{s}", .{full[start..end]}) catch unreachable;
        return line(guard, suffix);
    }

    fn hide(self: *Stream) Text {
        self.hidden = true;
        return .{};
    }
};

pub fn batchResult(guard: Guard, event: @import("../core/protocol.zig").BatchProgress, subject: []const u8) status.Note {
    var buf: [320]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("#{d} {s} · ", .{ event.index + 1, if (subject.len != 0) subject else "bash" }) catch unreachable;
    if (event.phase == .timed_out or event.phase == .cleanup_failed or event.phase == .canceled) {
        w.writeAll(@tagName(event.phase)) catch unreachable;
    } else if (event.signal) |signal| {
        var signal_buf: [40]u8 = undefined;
        w.writeAll(presentation.signalText(&signal_buf, signal)) catch unreachable;
    } else if (event.exit_code) |code| {
        w.print("exit {d}", .{code}) catch unreachable;
    } else w.writeAll(@tagName(event.phase)) catch unreachable;
    if (event.duration_ms) |ms| {
        w.writeAll(" · ") catch unreachable;
        @import("../presentation/activity.zig").formatDuration(&w, ms) catch unreachable;
    }
    return .{ .kind = switch (event.phase) {
        .succeeded => .success,
        .canceled, .skipped => .canceled,
        else => .failed,
    }, .text = line(guard, w.buffered()) };
}

pub const Result = struct {
    kind: status.Note.Kind,
    action: Text,
    output: Text = .{},
};

/// Only the shell's explicit stdout/stderr fields can produce output previews.
/// In particular a read_file result is never echoed into the footer.
pub fn summarize(a: std.mem.Allocator, guard: Guard, name: []const u8, summary: []const u8, value: Execution) Result {
    const failed = value.is_error or value.denied or value.cleanup_failed;
    var info: Result = .{ .kind = if (value.canceled) .canceled else if (failed) .failed else .success, .action = Text.from(summary) };
    var memory: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&memory);
    const outcome = presentation.Completion.fromExecution(value).outcome;
    if (outcome.interruptionLabel()) |label| {
        w.print("[{s}] {s}", .{ label, summary }) catch return info;
        return .{ .kind = if (outcome == .unknown) .failed else .canceled, .action = line(guard, w.buffered()) };
    }
    w.writeAll(summary) catch return info;
    if (value.denied) w.writeAll(" · denied") catch return info else if (value.cleanup_failed) w.writeAll(" · cleanup failed") catch return info;
    if (!failed and !value.canceled) if (value.file_stats) |file| {
        if (file.read) |lines| w.print(" · {d} lines{s}", .{ lines, if (file.partial) " (partial)" else "" }) catch return info;
        if (file.changes) |changes| w.print(" · ~{d} +{d} -{d}", .{ changes.modified, changes.added, changes.removed }) catch return info;
    };
    const shell = std.mem.eql(u8, name, "bash");
    if ((shell or failed) and value.text.len <= 256 * 1024 and !value.truncated) {
        const Facts = struct { stdout: []const u8 = "", stderr: []const u8 = "", exit_code: ?i64 = null, signal: ?i64 = null, timed_out: bool = false, @"error": ?[]const u8 = null };
        if (std.json.parseFromSlice(Facts, a, value.text, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            const facts = parsed.value;
            if (facts.timed_out) {
                w.writeAll(" · timeout") catch return info;
            } else if (facts.signal) |sig| {
                var signal_buf: [40]u8 = undefined;
                w.print(" · {s}", .{presentation.signalText(&signal_buf, sig)}) catch return info;
            } else if (facts.exit_code) |code| {
                w.print(" · exit {d}", .{code}) catch return info;
            }
            if (shell) {
                const output = if (facts.stderr.len > 0 and (failed or facts.stdout.len == 0)) facts.stderr else facts.stdout;
                info.output = line(guard, output);
            }
            if (failed and info.output.len == 0) if (facts.@"error") |reason| {
                info.output = line(guard, reason);
            };
        } else |_| {}
    }
    if (value.duration_ms) |ms| {
        w.writeAll(" · ") catch return info;
        @import("../presentation/activity.zig").formatDuration(&w, ms) catch return info;
    }
    info.action = line(guard, w.buffered());
    if (info.action.len == 0) info.action = .from("tool");
    return info;
}
