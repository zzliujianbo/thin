//! Bounded, UI-only background command metadata.
const std = @import("std");

pub const Id = struct {
    bytes: [64]u8 = @splat(0),
    len: usize = 0,

    pub fn from(raw: []const u8) Id {
        var result: Id = .{};
        for (raw) |ch| {
            if (result.len == result.bytes.len) break;
            result.bytes[result.len] = if (ch >= 0x21 and ch <= 0x7e) ch else '_';
            result.len += 1;
        }
        return result;
    }
    pub fn slice(self: *const Id) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Command = struct {
    bytes: [512]u8 = @splat(0),
    len: usize = 0,

    pub fn from(raw: []const u8) Command {
        var result: Command = .{};
        var i: usize = 0;
        while (i < raw.len and result.len < result.bytes.len) {
            const n = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
                result.bytes[result.len] = ' ';
                result.len += 1;
                i += 1;
                continue;
            };
            if (i + n > raw.len or !std.unicode.utf8ValidateSlice(raw[i..][0..n])) {
                result.bytes[result.len] = ' ';
                result.len += 1;
                i += 1;
                continue;
            }
            const code = std.unicode.utf8Decode(raw[i..][0..n]) catch unreachable;
            if (code < 0x20 or (code >= 0x7f and code <= 0x9f) or code == 0x2028 or code == 0x2029) {
                result.bytes[result.len] = ' ';
                result.len += 1;
            } else {
                if (result.len + n > result.bytes.len) break;
                @memcpy(result.bytes[result.len..][0..n], raw[i..][0..n]);
                result.len += n;
            }
            i += n;
        }
        return result;
    }
    pub fn slice(self: *const Command) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The list keeps the guarded command. Only the compact status may skip a
/// literal setup preamble. Never parse/evaluate a shell or inspect sourced files.
/// Take output bytes from the already guarded copy, never beyond its boundary.
pub fn summary(raw: []const u8, safe: Command) Command {
    // A clipped or shortened caption cannot prove the suffix is still part
    // of this command; it also cannot supply reliable raw byte offsets.
    if (raw.len != safe.len or std.mem.eql(u8, safe.slice(), "[command hidden]")) return safe;
    const end = raw.len;
    var at: usize = 0;
    while (at < end) {
        while (at < end and (raw[at] == ' ' or raw[at] == '\t' or raw[at] == '\n')) at += 1;
        if (std.mem.startsWith(u8, raw[at..end], "exec ") or std.mem.startsWith(u8, raw[at..end], "exec\t")) {
            at += 4;
            while (at < end and (raw[at] == ' ' or raw[at] == '\t')) at += 1;
            const first = at;
            while (at < end and literalPathByte(raw[at])) at += 1;
            const program = raw[first..at];
            if (program.len == 0 or program[0] == '-' or program[program.len - 1] == '/' or
                (at < end and raw[at] != ' ' and raw[at] != '\t' and raw[at] != '\n') or
                !std.mem.eql(u8, safe.slice()[first..at], program)) return safe;
            // A pipeline/list is not a single foreground executable. On ambiguous
            // syntax leave the original caption alone rather than inventing a title.
            if (std.mem.indexOfAny(u8, raw[at..end], "|;&\n`")) |_| return safe;
            var compact = Command.from(std.fs.path.basename(safe.slice()[first..at]));
            if (std.mem.trim(u8, raw[at..end], " \t\r\n").len != 0) {
                const dots = " …";
                if (compact.len + dots.len <= compact.bytes.len) {
                    @memcpy(compact.bytes[compact.len..][0..dots.len], dots);
                    compact.len += dots.len;
                }
            }
            return compact;
        }
        const start = at;
        while (at < end and raw[at] != ';' and raw[at] != '\n' and !std.mem.startsWith(u8, raw[at..end], "&&")) at += 1;
        if (at == end or !setupStep(std.mem.trim(u8, raw[start..at], " \t"))) return safe;
        at += if (raw[at] == '&') @as(usize, 2) else 1;
    }
    return safe;
}

fn literalPathByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_./+-", c) != null;
}

fn setupStep(step: []const u8) bool {
    if (std.mem.eql(u8, step, "set -a") or std.mem.eql(u8, step, "set +a")) return true;
    for ([_][]const u8{ "cd ", ". ", "source " }) |prefix| if (std.mem.startsWith(u8, step, prefix)) {
        const path = std.mem.trim(u8, step[prefix.len..], " \t");
        if (path.len == 0 or path[0] == '-') return false;
        for (path) |c| if (!literalPathByte(c)) return false;
        return true;
    };
    return false;
}

/// The opaque ID remains the control handle. Only a numeric sequence may
/// be used to disambiguate a job whose guarded title cannot be displayed.
pub fn displayName(id: *const Id, command: *const Command) Command {
    if (command.len != 0 and !std.mem.eql(u8, command.slice(), "[command hidden]")) return command.*;
    const raw = id.slice();
    var buf: [48]u8 = undefined;
    if (std.mem.lastIndexOfScalar(u8, raw, '-')) |dash| {
        if (std.fmt.parseUnsigned(u64, raw[dash + 1 ..], 10)) |seq| {
            return .from(std.fmt.bufPrint(&buf, "Job #{d}", .{seq +| 1}) catch unreachable);
        } else |_| {}
    }
    return .from("Job");
}

pub const Result = enum { success, failed, canceled };
pub const Failure = enum { exit, signal, spawn, timeout, cleanup, io };
pub const Terminal = struct {
    id: Id,
    command: Command,
    result: Result,
    duration_ms: u64,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    failure: ?Failure = null,
};
/// Same-host Io.Clock.awake milliseconds, never wall time or elapsed time.
pub const Job = struct { id: Id, command: Command, started_ms: u64 };
/// Watch carries the first running jobs in launch order; /jobs pages the entire registry.
pub const max_preview_rows = @import("display_limits.zig").max_terminal_rows;

/// Small watch invalidation token. The latest instance ID separates replacement
/// registries; no row pointers from a previous sample are compared or retained.
pub const Stamp = struct { revision: u64 = 0, latest_id: ?Id = null };

pub const View = struct {
    revision: u64 = 0, // owner-local; not a frontend elapsed clock
    active_count: usize = 0,
    latest: ?Job = null, // Compact status caption, not the list caption.
    preview: []const Job = &.{},

    /// Borrowed from this publication, never a live registry or wire document.
    pub fn rows(self: *const View) []const Job {
        return self.preview;
    }

    pub fn eql(self: *const View, other: View) bool {
        if (self.active_count != other.active_count or self.preview.len != other.preview.len or !std.meta.eql(self.latest, other.latest)) return false;
        for (self.preview, other.preview) |*l, *r| if (!std.meta.eql(l.*, r.*)) return false;
        return true;
    }

    pub fn stamp(self: View) Stamp {
        return if (self.latest) |job| .{ .revision = self.revision, .latest_id = job.id } else .{};
    }

    pub fn clone(self: View, a: std.mem.Allocator) !View {
        std.debug.assert(self.preview.len <= max_preview_rows);
        var copy = self;
        copy.preview = try a.dupe(Job, self.preview);
        return copy;
    }
};

pub const Action = enum { start, list, status, logs, stop };
pub const Caption = struct { action: Action, id: ?Id = null, command: ?Command = null };
