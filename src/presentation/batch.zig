//! Owned, display-only projection of one bash call. Indices are submission
//! slots, not event order. Never keep stdout/stderr or use them to infer state.
const std = @import("std");
const p = @import("../core/protocol.zig");
const clean = @import("../util/display_text.zig");
const Allocator = std.mem.Allocator;
const Phase = p.BatchProgress.Phase;

const diag = @import("../util/batch_display.zig");
pub const parsePrepareRejection = diag.parsePrepareRejection;

pub const Row = struct {
    command: []const u8 = "",
    truncated: bool = false,
    phase: ?Phase = .queued,
    /// Preparation failed or the host confirmed that the call never ran.
    not_started: bool = false,
    started_ms: ?u64 = null,
    duration_ms: ?u64 = null,
    exit_code: ?u8 = null,
    signal: ?u32 = null,

    fn setCommand(self: *Row, a: Allocator, command: []const u8) !void {
        const prefix = try clean.sanitizePrefix(a, command, 512);
        for (prefix.text) |*byte| if (byte.* == '\n' or byte.* == '\t') {
            byte.* = ' ';
        };
        a.free(self.command);
        self.command = prefix.text;
        self.truncated = prefix.truncated;
    }
};

pub const Batch = struct {
    rows: []Row,
    rejection: ?diag.PrepareRejection = null,

    pub fn init(a: Allocator, count: usize) !Batch {
        std.debug.assert(count >= 1 and count <= p.BatchProgress.max_commands);
        const rows = try a.alloc(Row, count);
        @memset(rows, .{});
        return .{ .rows = rows };
    }

    pub fn fromArguments(a: Allocator, object: std.json.ObjectMap) !?Batch {
        const commands = object.get("commands") orelse return null;
        if (commands != .array or commands.array.items.len == 0 or commands.array.items.len > p.BatchProgress.max_commands or object.contains("command")) return null;
        if (object.get("background")) |v| if (v != .bool or v.bool) return null;
        for (commands.array.items) |item| {
            if (item != .object) return null;
            const command = item.object.get("command") orelse return null;
            if (command != .string or command.string.len == 0 or std.mem.findScalar(u8, command.string, 0) != null) return null;
        }
        const batch = try init(a, commands.array.items.len);
        errdefer batch.deinit(a);
        for (batch.rows, commands.array.items) |*row, item| try row.setCommand(a, item.object.get("command").?.string);
        return batch;
    }

    pub fn deinit(self: Batch, a: Allocator) void {
        for (self.rows) |row| a.free(row.command);
        a.free(self.rows);
    }

    pub fn clone(self: Batch, a: Allocator) !Batch {
        var copy = try init(a, self.rows.len);
        errdefer copy.deinit(a);
        copy.rejection = self.rejection;
        for (self.rows, copy.rows) |row, *dest| {
            const command = try a.dupe(u8, row.command);
            dest.* = row;
            dest.command = command;
        }
        return copy;
    }

    pub fn update(self: Batch, a: Allocator, progress: p.BatchProgress) !void {
        if (progress.total != self.rows.len or progress.index >= self.rows.len) return;
        const row = &self.rows[progress.index];
        if (row.command.len == 0) try row.setCommand(a, progress.command);
        row.phase = progress.phase;
        row.started_ms = progress.started_ms;
        row.duration_ms = progress.duration_ms;
        row.exit_code = progress.exit_code;
        row.signal = progress.signal;
    }

    pub fn settleResult(self: *Batch, a: Allocator, result: @import("../core/runtime.zig").Execution) !void {
        const interruption = result.interruption();
        if (interruption == .not_started) {
            self.markNotStarted();
            return;
        }
        if (result.is_error and result.duration_ms == null and !result.denied and !result.canceled and !result.truncated and !result.cleanup_failed) {
            if (try parsePrepareRejection(a, result.text, self.rows.len)) |rejection| {
                self.rejection = rejection;
                self.markNotStarted();
                return;
            }
        }
        try self.settle(a, result.text, result.denied or interruption == .skipped);
    }

    fn markNotStarted(self: Batch) void {
        for (self.rows) |*row| {
            if (row.phase == .queued or row.phase == .running) {
                // An observed start remains a start with no reported end.
                row.not_started = row.phase == .queued and row.started_ms == null;
                row.phase = null;
            }
        }
    }

    /// The canonical result envelope is 1-based. Match its structured index
    /// and command, not its arrival order. A cropped result never overrides
    /// observed terminal facts or fabricates an exit/time for a missing row.
    pub fn settle(self: Batch, a: Allocator, body: []const u8, skipped: bool) !void {
        for (self.rows) |*row| if (row.phase == .queued or row.phase == .running) {
            row.phase = if (skipped and row.phase == .queued and row.started_ms == null) .skipped else null;
        };
        // A fully observed live group (or a skipped group) needs no result
        // parsing at all, irrespective of stdout/stderr sizes.
        for (self.rows) |row| {
            if (row.phase == null) break;
        } else return;
        const Item = struct {
            index: usize,
            command: []const u8,
            phase: ?Phase = null,
            failed: ?bool = null,
            skipped: bool = false,
            timed_out: bool = false,
            canceled: bool = false,
            cleanup_failed: bool = false,
            exit_code: ?u8 = null,
            signal: ?u32 = null,
            duration_ms: ?u64 = null,
        };
        const parsed = std.json.parseFromSlice(struct { commands: []Item }, a, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        if (parsed.value.commands.len != self.rows.len) return;
        for (parsed.value.commands, 0..) |item, i| if (item.index != i + 1) return;
        for (parsed.value.commands, 0..) |item, i| {
            // Live, measured terminal states outrank legacy/coarser facts.
            const row = &self.rows[i];
            if (row.phase != null) continue;
            var check: Row = .{};
            try check.setCommand(a, item.command);
            defer a.free(check.command);
            if (!std.mem.eql(u8, row.command, check.command) or row.truncated != check.truncated) continue;
            row.phase = item.phase orelse if (item.skipped) .skipped else if (item.cleanup_failed) .cleanup_failed else if (item.canceled) .canceled else if (item.timed_out) .timed_out else if (item.failed) |failed| (if (failed) @as(Phase, .failed) else @as(Phase, .succeeded)) else null;
            row.exit_code = item.exit_code;
            row.signal = item.signal;
            row.duration_ms = item.duration_ms;
        }
    }
};
