//! Convert a known model-issued bash batch's result into UI-only data.
//! The Runtime retains the canonical result; captured streams, error prose
//! and future fields are never copied into this display envelope.
const std = @import("std");
const p = @import("../core/protocol.zig");
const text = @import("display_text.zig");

const Command = @import("../core/background_status.zig").Command;

/// One safe command line per child; a long command never consumes another
/// child's space. The visible marker works even without canonical arguments.
pub fn caption(raw: []const u8) struct { command: Command, clipped: bool } {
    const max: usize = 384; // Below the producer's bounded UTF-8 prefix.
    if (raw.len <= max) return .{ .command = .from(raw), .clipped = false };
    const suffix = "…";
    var end: usize = max - suffix.len;
    while (end > 0 and (raw[end] & 0xc0) == 0x80) end -= 1;
    var command = Command.from(raw[0..end]);
    @memcpy(command.bytes[command.len..][0..suffix.len], suffix);
    command.len += suffix.len;
    return .{ .command = command, .clipped = true };
}

const Row = struct {
    index: usize,
    command: []const u8,
    phase: ?p.BatchProgress.Phase = null,
    failed: ?bool = null,
    skipped: bool = false,
    canceled: bool = false,
    timed_out: bool = false,
    cleanup_failed: bool = false,
    started_ms: ?u64 = null,
    duration_ms: ?u64 = null,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
};

/// Only these fixed preparation errors can prove that no command ran.
const ArgumentError = enum {
    InvalidCommandTimeout,
    InvalidCommand,
    InvalidBackgroundTitle,
    InvalidNumber,
    UnexpectedToken,
    UnknownField,
    DuplicateField,
    MissingField,
    InvalidUtf8,
    Overflow,
};
pub const PrepareRejection = union(enum) { legacy, blocked: p.BatchRejection, invalid: ArgumentError };

/// Allow only the exact fixed prepare diagnostic, never error-shaped command output.
/// Larger results cannot be these envelopes and need no extra JSON parse.
pub fn parsePrepareRejection(a: std.mem.Allocator, body: []const u8, count: usize) !?PrepareRejection {
    if (body.len > 512) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const object = parsed.value.object;
    const op = object.get("operation") orelse return null;
    const err = object.get("error") orelse return null;
    if (op != .string or !std.mem.eql(u8, op.string, "bash_prepare") or err != .string) return null;
    if (!std.mem.eql(u8, err.string, "HighRiskBatch")) {
        if (object.count() != 2) return null;
        return .{ .invalid = std.meta.stringToEnum(ArgumentError, err.string) orelse return null };
    }
    if (object.count() == 2) return .legacy;
    if (object.count() != 4) return null;
    const index = object.get("blocked_index") orelse return null;
    const risk = object.get("risk") orelse return null;
    if (index != .integer or index.integer < 1 or index.integer > p.BatchProgress.max_commands or risk != .string) return null;
    const slot: u8 = @intCast(index.integer);
    if (slot > count) return null;
    return .{ .blocked = .{ .blocked_index = slot, .risk = std.meta.stringToEnum(p.BatchRiskKind, risk.string) orelse return null } };
}

pub fn project(a: std.mem.Allocator, body: []const u8) ![]u8 {
    if (p.ToolResult.interruptionText(body) != null) return a.dupe(u8, body);
    if (try parsePrepareRejection(a, body, p.BatchProgress.max_commands) != null) return a.dupe(u8, body);
    var parsed = std.json.parseFromSlice(struct { commands: []Row }, a, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return a.dupe(u8, ""), // malformed or synthetic result: no raw fallback
    };
    defer parsed.deinit();
    const rows = parsed.value.commands;
    if (rows.len == 0 or rows.len > p.BatchProgress.max_commands) return a.dupe(u8, "");
    for (rows, 0..) |*row, i| {
        if (row.index != i + 1) return a.dupe(u8, "");
        // The renderer checks the sanitized 512-byte prefix AND whether it
        // was clipped. Keep one more whole scalar to preserve that fact. At
        // most 20 such commands fit well below the Bridge's result budget.
        row.command = (try text.sanitizePrefix(parsed.arena.allocator(), row.command, 516)).text;
    }
    return std.json.Stringify.valueAlloc(a, parsed.value, .{ .emit_null_optional_fields = false });
}

pub fn isBatchCall(a: std.mem.Allocator, call: p.ToolCall) !bool {
    if (!std.mem.eql(u8, call.name, "bash")) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, a, call.arguments, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    return parsed.value == .object and parsed.value.object.contains("commands");
}
