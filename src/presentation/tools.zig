//! 前端共享的工具展示数据和 canonical FIFO。只展示，不解析执行参数或授予权限。
//! 不依赖终端宽度/ANSI/图标，也不把原始工具结果 JSON 作为展示正文；失败原因只从
//! 本项目自有的信封字段或结果首行提取，且由调用方拥有并再次按行宽裁剪。
const std = @import("std");
const p = @import("../core/protocol.zig");
const r = @import("../core/runtime.zig");
const clean = @import("../util/display_text.zig");
const file_diagnostic = @import("../tools/file_diagnostic.zig");
const tool_preview = @import("../core/tool_preview.zig");
pub const FileStats = @import("../util/line_stats.zig").File;
pub const call_limit = 256;
pub const Batch = @import("batch.zig").Batch;

pub fn subtaskLabel(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "subagent")) return "start subtask";
    if (std.mem.eql(u8, name, "send_subagent_message")) return "message subtask";
    if (std.mem.eql(u8, name, "subagent_status")) return "subtask status";
    if (std.mem.eql(u8, name, "get_subagent_result")) return "subtask result";
    if (std.mem.eql(u8, name, "cancel_subagent")) return "cancel subtask";
    return null;
}

pub fn isAgent(name: []const u8) bool {
    return subtaskLabel(name) != null;
}

pub const Kind = @import("../core/progress.zig").Kind;

fn stringField(value: ?std.json.Value) ?tool_preview.Field {
    const v = value orelse return null;
    return if (v == .string) .{ .text = v.string } else null;
}

// Hash the complete parsed arguments, not a display label. Object spelling
// and key order may change on a retry. Array order and string bytes matter.
fn hashArgument(hash: *std.hash.Wyhash, value: std.json.Value, depth: u8) bool {
    if (depth == 0) return false;
    std.hash.autoHash(hash, std.meta.activeTag(value));
    switch (value) {
        .null => {},
        .bool => |b| std.hash.autoHash(hash, b),
        .string, .number_string => |s| std.hash.autoHashStrat(hash, s, .Deep),
        .integer, .float => unreachable, // parse_numbers is disabled to preserve exact numeric text.
        .array => |items| {
            std.hash.autoHash(hash, items.items.len);
            for (items.items) |item| if (!hashArgument(hash, item, depth - 1)) return false;
        },
        .object => |object| {
            const Order = struct {
                keys: []const []const u8,
                pub fn lessThan(ctx: @This(), i: usize, j: usize) bool {
                    return std.mem.lessThan(u8, ctx.keys[i], ctx.keys[j]);
                }
            };
            // Only the temporary caption parser owns these entries.
            var fields = object;
            fields.sortUnstable(Order{ .keys = fields.keys() });
            std.hash.autoHash(hash, fields.count());
            for (fields.keys(), fields.values()) |key, item| {
                std.hash.autoHashStrat(hash, key, .Deep);
                if (!hashArgument(hash, item, depth - 1)) return false;
            }
        },
    }
    return true;
}

pub const Outcome = enum {
    pending,
    success,
    failed,
    canceled,
    denied,
    skipped,
    not_started,
    unknown,

    pub fn interruptionLabel(self: Outcome) ?[]const u8 {
        return switch (self) {
            .skipped => "skipped after new input",
            .not_started => "not started",
            .unknown => "result unknown, check before retrying",
            else => null,
        };
    }

    pub fn needsAttention(self: Outcome) bool {
        return self == .failed or self == .unknown;
    }
};

/// 字段可直接用于 Web view/DTO。detail 是有界安全文本(非HTML)，没有终端cell裁剪；
/// unavailable(null)与实际空command/path不同。truncated不能冒充完整参数。
pub const Call = struct {
    kind: Kind,
    /// Transient display correlation only. Never use a clipped label as a retry key.
    retry_key: ?u64 = null,
    /// Unknown tools keep their own bounded name; null for known kinds.
    name: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    truncated: bool = false,
    batch: ?Batch = null,
    display: ?@import("../core/background_status.zig").Caption = null,

    pub fn init(a: std.mem.Allocator, name: []const u8, arguments: []const u8) !Call {
        const kind = Kind.fromName(name);
        const large = arguments.len > 64 * 1024;
        if (arguments.len == 0) return bare(a, name, kind);
        if (large and kind != .bash) {
            // Replayed calls have no live tool_view. Scan the whole object
            // with fixed storage, including when content precedes the path.
            switch (kind) {
                .read, .write, .edit, .image => {
                    var extractor: tool_preview.Extractor = .{};
                    extractor.feed(arguments);
                    if (extractor.finish()) return caption(a, name, kind, extractor.snapshot(), .canonical);
                },
                else => {},
            }
            return bare(a, name, kind);
        }
        const parsed = std.json.parseFromSlice(std.json.Value, a, arguments, .{ .allocate = .alloc_if_needed, .max_value_len = arguments.len, .parse_numbers = false }) catch |err| {
            if (err == error.OutOfMemory) return err;
            return bare(a, name, kind);
        };
        defer parsed.deinit();
        if (parsed.value != .object) return bare(a, name, kind);
        var hash = std.hash.Wyhash.init(0);
        hash.update(name);
        const key = if (kind != .other and kind != .background and hashArgument(&hash, parsed.value, 16)) hash.final() else null;
        const object = parsed.value.object;
        if (kind == .bash) {
            if (try Batch.fromArguments(a, object)) |batch| {
                errdefer batch.deinit(a);
                const count = try std.fmt.allocPrint(a, "{d} command{s}", .{ batch.rows.len, if (batch.rows.len == 1) "" else "s" });
                return .{ .kind = kind, .batch = batch, .detail = count, .retry_key = key };
            }
        }
        if (large) return .{ .kind = kind };
        const command = object.get("command");
        var call = try caption(a, name, kind, .{
            .command = stringField(command),
            // For unknown tools even a present non-string command masks path.
            // Preserve that fact before projecting into string-only fields.
            .path = if (kind == .other and command != null) null else stringField(object.get("path")),
            .action = stringField(object.get("action")),
            .topic = stringField(object.get("topic")),
        }, .canonical);
        if (call.detail != null) call.retry_key = key;
        return call;
    }

    /// Typed, display-only fields, extracted before a Bridge can clip raw JSON.
    /// Missing fields remain unknown; no string repair or execution validation.
    pub fn fromFields(a: std.mem.Allocator, name: []const u8, fields: tool_preview.Snapshot) !Call {
        return caption(a, name, Kind.fromName(name), fields, .preview);
    }

    fn bare(a: std.mem.Allocator, name: []const u8, kind: Kind) !Call {
        return .{ .kind = kind, .name = if (kind == .other) (try bounded(a, name)).text else null };
    }

    const Source = enum { canonical, preview };

    fn caption(a: std.mem.Allocator, name: []const u8, kind: Kind, fields: tool_preview.Snapshot, source: Source) !Call {
        var call = try bare(a, name, kind);
        errdefer call.deinit(a);
        // Only the service's guarded display metadata may supply child labels.
        if (isAgent(name)) return call;
        const field = switch (kind) {
            .memory => {
                const action = fields.action orelse return call;
                if (action.truncated) return call;
                const op = std.meta.stringToEnum(enum { list, read, write, delete, search, stats, append, update, merge }, action.text) orelse return call;
                if (op == .search or op == .stats) {
                    try call.setDetail(a, action);
                    return call;
                }
                const topic = if (op == .list) null else fields.topic;
                const target = if (op == .list) "core/index" else if (topic) |v| v.text else switch (source) {
                    .canonical => "(topic unavailable)",
                    .preview => {
                        // More fields may arrive. Show only the complete action.
                        try call.setDetail(a, action);
                        return call;
                    },
                };
                const suffix: []const u8 = if (topic != null and !topic.?.truncated and !std.mem.endsWith(u8, target, ".md")) ".md" else "";
                const raw = try std.fmt.allocPrint(a, "{s} {s}{s}", .{ action.text, target, suffix });
                defer a.free(raw);
                try call.setDetail(a, .{ .text = raw, .truncated = topic != null and topic.?.truncated });
                return call;
            },
            .background => return call, // The prepared host caption owns this row.
            .bash => fields.command,
            .read, .write, .edit, .image => fields.path,
            .other => fields.command orelse fields.path,
        };
        if (field) |value| try call.setDetail(a, value);
        return call;
    }

    fn setDetail(self: *Call, a: std.mem.Allocator, field: tool_preview.Field) !void {
        const detail = try bounded(a, field.text);
        self.detail = detail.text;
        self.truncated = detail.truncated or field.truncated;
    }

    pub fn deinit(self: Call, a: std.mem.Allocator) void {
        if (self.name) |name| a.free(name);
        if (self.detail) |detail| a.free(detail);
        if (self.batch) |batch| batch.deinit(a);
    }
};

const Bounded = struct { text: []const u8, truncated: bool = false };

fn bounded(a: std.mem.Allocator, bytes: []const u8) !Bounded {
    const prefix = try clean.sanitizePrefix(a, bytes, 512);
    for (prefix.text) |*byte| if (byte.* == '\n' or byte.* == '\t') {
        byte.* = ' ';
    };
    return .{ .text = prefix.text, .truncated = prefix.truncated };
}

/// 数字原样保留 unknown/partial；失败/取消不能借数字声称操作已经完成。
pub const Completion = struct {
    outcome: Outcome,
    file_stats: ?FileStats,
    duration_ms: ?u64 = null,
    display: ?@import("../core/background_status.zig").Caption = null,

    pub fn fromExecution(result: r.Execution) Completion {
        const outcome: Outcome = if (result.interruption()) |state| switch (state) {
            .skipped => .skipped,
            .not_started => .not_started,
            .unknown => .unknown,
        } else if (result.cleanup_failed) .failed else if (result.canceled) .canceled else if (result.denied) .denied else if (result.is_error) .failed else .success;
        const handoff = if (result.display) |display| display.action == .start and outcome == .success else false;
        return .{ .outcome = outcome, .file_stats = if (outcome == .success) result.file_stats else null, .duration_ms = if (handoff) null else result.duration_ms, .display = result.display };
    }
};

/// Bounded excerpt kept from an arbitrary failure body. The row clips it again to
/// the terminal width, so this is a memory bound, not a layout decision.
const reason_bytes = 512;

/// Owned, bounded, frontend-neutral reason for one failed call; the caller owns
/// the returned slice. File tools return a typed error or a guarded path envelope;
/// bash results are our own JSON envelope so only
/// its failure facts (timeout, signal, exit code, first stderr line) surface
/// instead of the raw envelope, and other tools expose their JSON error message
/// or the sanitized first line of their result. An empty body has nothing to show.
pub fn failureReason(a: std.mem.Allocator, kind: Kind, result: r.Execution) !?[]const u8 {
    if (result.cleanup_failed) return try a.dupe(u8, "cleanup failed");
    if (Completion.fromExecution(result).outcome != .failed) return null;
    switch (kind) {
        .read, .image, .edit, .write => return fileReason(a, result.text),
        .memory => return memoryReason(a, result.text),
        else => {},
    }
    if (kind == .bash) return try bashReason(a, result.text) orelse try a.dupe(u8, "command failed");
    if (try jsonError(a, result.text)) |message| return message;
    return excerpt(a, result.text);
}

// Unlike []const u8, this wire field cannot be populated from an array of bytes.
const WireString = struct {
    bytes: []const u8,

    pub fn jsonParse(a: std.mem.Allocator, reader: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(reader.*))!@This() {
        if (try reader.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .bytes = try std.json.innerParse([]const u8, a, reader, options) };
    }
};

/// Only known host errors may reach the transcript. A saved tool body can
/// contain private notes, including strings that look like error names.
pub fn memoryReason(a: std.mem.Allocator, body: []const u8) !?[]const u8 {
    const text = std.mem.trim(u8, body, " \t\r\n");
    if (text.len == 0) return null;
    const fallback = "memory operation failed";
    if (text.len > 256) return try a.dupe(u8, fallback);
    const Fields = struct { @"error": WireString };
    const parsed = if (text[0] == '{') std.json.parseFromSlice(Fields, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return try a.dupe(u8, fallback),
    } else null;
    defer if (parsed) |value| value.deinit();
    const name = if (parsed) |value| value.value.@"error".bytes else text;
    const hints = [_]struct { []const u8, []const u8 }{
        .{ "ReadMemoryBeforeReplacing", "Topic exists. Run memory read and use its revision." },
        .{ "MemoryConflictReadAgain", "Read again. Omit revision only for a new topic." },
        .{ "AmbiguousMemoryUpdate", "Use a longer, unique old_text." },
        .{ "MissingMemoryText", "Provide old_text for the update." },
        .{ "MissingMemoryContent", "Provide content to save." },
        .{ "InvalidMemoryTopic", "Use 1-64 characters matching [a-z0-9][a-z0-9-]*." },
        .{ "InvalidMemoryArguments", "Check the fields for this action." },
        .{ "SensitiveMemoryMaterial", "Sensitive data blocked." },
        .{ "BinaryFile", "Use plain text without control characters." },
        .{ "FileSystemError", "Check project storage and verify the topic before retrying." },
    };
    for (hints) |pair| {
        if (std.mem.eql(u8, name, pair[0])) return try std.fmt.allocPrint(a, "{s} · {s}", pair);
    }
    for ([_][]const u8{
        "MemoryDisabled",   "LegacyMemoryRecord",   "InvalidKnowledgeRecord", "MissingMemoryTopic",
        "InvalidText",      "InvalidUtf8",          "UnknownField",           "DuplicateField",
        "MissingField",     "UnexpectedToken",      "InvalidEnumTag",         "AccessDenied",
        "PermissionDenied", "FileNotFound",         "IsDir",                  "NotDir",
        "OutsideRoot",      "ProtectedSessionFile", "SymlinkNotAllowed",      "NotRegularFile",
        "NoSpaceLeft",      "ReadOnlyFileSystem",   "DiskQuota",              "FileTooBig",
        "FileTooLarge",     "FileChanged",          "PathAlreadyExists",      "Timeout",
        "Busy",
    }) |known| {
        if (std.mem.eql(u8, name, known)) return try a.dupe(u8, known);
    }
    return try a.dupe(u8, fallback);
}

/// A prepare/guard/fatal error is a bare Zig identifier. Do not print a raw
/// argument object, arbitrary failure body or malformed persisted envelope.
pub fn fileReason(a: std.mem.Allocator, body: []const u8) !?[]const u8 {
    if (body.len == 0) return null;
    if (file_diagnostic.isErrorName(body)) return try a.dupe(u8, body);
    const fallback = "file operation failed";
    if (body.len > file_diagnostic.max_wire_bytes or body[0] != '{') return try a.dupe(u8, fallback);
    const Fields = struct {
        @"error": WireString,
        operation: WireString,
        path: WireString,
        edit_index: ?usize = null,
        match_count: ?usize = null,
        match_lines: ?[]const usize = null,
    };
    const parsed = std.json.parseFromSlice(Fields, a, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return try a.dupe(u8, fallback),
    };
    defer parsed.deinit();
    const facts = parsed.value;
    const operation = std.meta.stringToEnum(file_diagnostic.Operation, facts.operation.bytes) orelse return try a.dupe(u8, fallback);
    if (!file_diagnostic.isErrorName(facts.@"error".bytes) or facts.path.bytes.len == 0 or std.mem.indexOf(u8, facts.path.bytes, "://") != null) return try a.dupe(u8, fallback);
    const path = try file_diagnostic.safePath(a, facts.path.bytes);
    defer a.free(path);
    if (facts.edit_index != null or facts.match_count != null or facts.match_lines != null) {
        if (operation != .edit or !std.mem.eql(u8, facts.@"error".bytes, "AmbiguousEdit")) return try a.dupe(u8, fallback);
        const index = facts.edit_index orelse 0;
        const count = facts.match_count orelse 0;
        const lines = facts.match_lines orelse return try a.dupe(u8, fallback);
        if (index == 0 or count < 2 or lines.len != @min(count, file_diagnostic.max_match_lines)) return try a.dupe(u8, fallback);
        // Put the actionable facts before the path so narrow terminals keep them.
        var buf: [file_diagnostic.max_wire_bytes]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.print("AmbiguousEdit: edit #{d}, {d} matches (lines ", .{ index, count });
        for (lines, 0..) |line, i| {
            if (line == 0 or (i > 0 and line < lines[i - 1])) return try a.dupe(u8, fallback);
            if (i > 0) try w.writeAll(", ");
            try w.print("{d}", .{line});
        }
        if (lines.len < count) try w.writeAll(", …");
        try w.print("). Add more context. {s}", .{path});
        return try a.dupe(u8, w.buffered());
    }
    return try std.fmt.allocPrint(a, "{s}: {s} {s}", .{ facts.@"error".bytes, @tagName(operation), path });
}

/// Other executors answer with our own `{"error": ...}` envelope. Return the
/// message alone so a row never shows the envelope itself.
fn jsonError(a: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return null;
    var parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .allocate = .alloc_if_needed, .max_value_len = 1024 * 1024 }) catch return null;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return null,
    };
    const message = if (object.get("error")) |value| switch (value) {
        .string => |line| line,
        else => "",
    } else "";
    return excerpt(a, message);
}

/// Display facts that survive clipping of a command's output.
/// The parser skips stdout/stderr without materializing them.
pub const BashStatus = struct {
    timed_out: bool = false,
    signal: ?i64 = null,
    exit_code: ?i64 = null,

    pub fn parse(a: std.mem.Allocator, body: []const u8) !?BashStatus {
        const parsed = std.json.parseFromSlice(BashStatus, a, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        defer parsed.deinit();
        if (!parsed.value.timed_out and parsed.value.signal == null and parsed.value.exit_code == null) return null;
        return parsed.value;
    }
};

/// Only return fixed labels. Neither a saved child report nor a background
/// command's output is suitable for automatic display as a failure reason.
pub fn managementFailure(a: std.mem.Allocator, scope: enum { background, startup, subtask }, result: r.Execution) !?[]const u8 {
    if (!result.is_error or result.denied or result.canceled or result.cleanup_failed) return null;
    if (result.truncated) return "result truncated";
    const body = result.text;
    if (body.len == 0 or body.len > 1024) return null;
    if (body[0] != '{') {
        const known: []const [2][]const u8 = switch (scope) {
            .startup => return null,
            .background => &.{
                .{ "InvalidBackgroundQuery", "invalid background query" },
                .{ "BackgroundDisabled", "background jobs are disabled" },
                .{ "BackgroundUnavailable", "background jobs are unavailable" },
            },
            .subtask => &.{
                .{ "InvalidSubagentTask", "invalid task description" },
                .{ "InvalidSubagentName", "invalid subtask name" },
                .{ "InvalidSubagentContext", "invalid subtask context" },
                .{ "InvalidSubagentModel", "expected provider/name" },
                .{ "InvalidSubagentEffort", "invalid reasoning level" },
                .{ "InvalidSubagentId", "invalid subtask ID" },
                .{ "UnknownSubagentId", "unknown subtask ID" },
                .{ "InvalidSubagentMessage", "invalid message" },
                .{ "SubagentDisabled", "subtasks are disabled" },
                .{ "SubagentUnavailable", "subtasks are unavailable" },
                .{ "SubagentFinished", "subtask no longer accepts messages" },
                .{ "SubagentNotBegun", "subtask has not started" },
                .{ "SubagentIdExhausted", "no subtask IDs available" },
                .{ "SubagentModelSelectionUnavailable", "selection unavailable for this subtask" },
                .{ "UnsupportedSubagentProtocol", "unsupported protocol" },
                .{ "UseSubagentStatus", "check subtask status first" },
                .{ "UnsupportedReasoningEffort", "unsupported reasoning level" },
                .{ "ChildReportPending", "subtask report pending" },
                .{ "MissingField", "missing field" },
                .{ "DuplicateField", "duplicate field" },
                .{ "UnknownField", "unknown field" },
                .{ "UnexpectedToken", "unexpected argument type" },
                .{ "InvalidNumber", "invalid number" },
                .{ "InvalidEnumTag", "invalid option" },
            },
        };
        for (known) |pair| if (std.mem.eql(u8, body, pair[0])) return pair[1];
        return null;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    if (scope == .subtask) {
        const code = stringField(obj.get("code")) orelse return null;
        if (obj.count() == 3 and stringField(obj.get("error")) != null and stringField(obj.get("hint")) != null and
            std.mem.eql(u8, code.text, "UnsupportedReasoningEffort"))
            return "unsupported reasoning level";
        return null;
    }
    if (scope == .background and obj.count() == 1) {
        const err = stringField(obj.get("error")) orelse return null;
        return if (std.mem.eql(u8, err.text, "invalid background arguments")) "invalid background arguments" else null;
    }
    const id = stringField(obj.get("id")) orelse return null;
    if (!@import("../core/background.zig").validId(id.text)) return null;
    if (scope == .background and obj.count() == 2) {
        const err = stringField(obj.get("error")) orelse return null;
        for ([_][]const u8{ "unknown background id", "invalid log offset" }) |label| {
            if (std.mem.eql(u8, err.text, label)) return label;
        }
    }
    if (scope == .startup and obj.count() == 3) {
        const state = stringField(obj.get("state")) orelse return null;
        const reason = stringField(obj.get("reason")) orelse return null;
        if (!std.mem.eql(u8, state.text, "failed")) return null;
        for ([_][]const u8{ "startup timed out", "startup failed" }) |label| {
            if (std.mem.eql(u8, reason.text, label)) return label;
        }
    }
    return null;
}

/// Host failures contain only a phase and a Zig error name, never process output.
/// A nonmatching envelope has no host reason; a successful result is owned.
pub fn bashHostReason(a: std.mem.Allocator, body: []const u8) !?[]const u8 {
    if (body.len > 1024) return null;
    const Fields = struct { operation: WireString, @"error": WireString };
    const parsed = std.json.parseFromSlice(Fields, a, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    const op = parsed.value.operation.bytes;
    const label = if (std.mem.eql(u8, op, "bash_prepare")) "Preparing command" else if (std.mem.eql(u8, op, "bash_execute")) "Running command" else return null;
    const cause = parsed.value.@"error".bytes;
    if (!file_diagnostic.isErrorName(cause)) return null;
    return try std.fmt.allocPrint(a, "{s}: {s}", .{ label, cause });
}

/// bash results are the executor's JSON envelope. Only its structured failure
/// facts become a reason; a synthetic or malformed body never reaches a row.
fn bashReason(a: std.mem.Allocator, text: []const u8) !?[]const u8 {
    // The envelope is our own bash result: stdout/stderr may legitimately be
    // larger than the old 1 MiB string cap, and parsing must still see the
    // exit code and first lines.
    var parsed = std.json.parseFromSlice(std.json.Value, a, text, .{ .allocate = .alloc_if_needed }) catch return null;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return null,
    };
    if (object.contains("operation")) return bashHostReason(a, text);
    if (object.get("timed_out")) |value| switch (value) {
        .bool => |flag| if (flag) return try a.dupe(u8, "timed out"),
        else => {},
    };
    if (object.get("signal")) |value| switch (value) {
        .integer => |number| return try signalReason(a, number),
        else => {},
    };
    const code: ?i64 = if (object.get("exit_code")) |value| switch (value) {
        .integer => |number| number,
        else => null,
    } else null;
    if (code == null or code.? == 0) return null;
    const stderr = if (object.get("stderr")) |value| switch (value) {
        .string => |body| body,
        else => "",
    } else "";
    const stdout = if (object.get("stdout")) |value| switch (value) {
        .string => |body| body,
        else => "",
    } else "";
    const lines = nonEmptyLines(stderr);
    if (lines.first) |first_raw| {
        const first = try excerpt(a, first_raw);
        defer if (first) |value| a.free(value);
        if (first) |value| {
            if (lines.last) |last_raw| if (!std.mem.eql(u8, first_raw, last_raw)) {
                const last = try excerpt(a, last_raw);
                defer if (last) |item| a.free(item);
                if (last) |item| if (!std.mem.eql(u8, value, item))
                    return try std.fmt.allocPrint(a, "exit {d}: {s} ... {s}", .{ code.?, value, item });
            };
            return try std.fmt.allocPrint(a, "exit {d}: {s}", .{ code.?, value });
        }
    }
    // No printable stderr line: stdout is only a fallback diagnostic, clearly
    // labelled so it can never pass for the error channel.
    if (try excerpt(a, stdout)) |line| {
        defer a.free(line);
        return try std.fmt.allocPrint(a, "exit {d} (stderr empty); stdout: {s}", .{ code.?, line });
    }
    return try std.fmt.allocPrint(a, "exit {d} (stderr empty)", .{code.?});
}

pub fn signalReason(a: std.mem.Allocator, number: i64) ![]u8 {
    var buf: [40]u8 = undefined;
    return std.fmt.allocPrint(a, "Command stopped · {s}", .{signalText(&buf, number)});
}

/// Shared by local commands, batch rows and child activity.
/// The longest fallback is "signal " and one signed 64-bit integer.
pub fn signalText(buf: *[40]u8, number: i64) []const u8 {
    if (signalLabel(number)) |label| return std.fmt.bufPrint(buf, "{s} ({d})", .{ label, number }) catch unreachable;
    return std.fmt.bufPrint(buf, "signal {d}", .{number}) catch unreachable;
}

/// Common signal names whose numbers are identical on Linux and macOS. Other
/// signals stay numeric instead of being guessed.
fn signalLabel(number: i64) ?[]const u8 {
    return switch (number) {
        2 => "SIGINT",
        9 => "SIGKILL",
        11 => "SIGSEGV",
        13 => "SIGPIPE",
        15 => "SIGTERM",
        else => null,
    };
}

const LinePair = struct { first: ?[]const u8 = null, last: ?[]const u8 = null };

fn nonEmptyLines(body: []const u8) LinePair {
    var first: ?[]const u8 = null;
    var last: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        if (first == null) first = line;
        last = line;
    }
    return .{ .first = first, .last = last };
}

/// Sanitized, single-line, bounded excerpt of a failure body. Null when nothing
/// printable remains.
fn excerpt(a: std.mem.Allocator, body: []const u8) !?[]const u8 {
    const text = std.mem.trimStart(u8, body, " \t\r\n");
    if (text.len == 0) return null;
    const prefix = try clean.sanitizePrefix(a, text, reason_bytes);
    defer a.free(prefix.text);
    const end = std.mem.indexOfAny(u8, prefix.text, "\r\n") orelse prefix.text.len;
    const line = std.mem.trim(u8, prefix.text[0..end], " \t");
    if (line.len == 0) return null;
    const out = try a.dupe(u8, line);
    for (out) |*byte| {
        if (byte.* == '\t') byte.* = ' ';
    }
    return out;
}

/// 成员拥有各Call；take交出唯一所有权。调用方收到started/result后依次消费，
/// 包括没有started的prepare失败或deny。只使用canonical块，不采信tool_preview。
pub const Queue = struct {
    items: std.ArrayList(Call) = .empty,
    cursor: usize = 0,

    pub fn clear(self: *Queue, a: std.mem.Allocator) void {
        for (self.items.items[self.cursor..]) |call| call.deinit(a);
        self.items.clearRetainingCapacity();
        self.cursor = 0;
    }
    pub fn deinit(self: *Queue, a: std.mem.Allocator) void {
        self.clear(a);
        self.items.deinit(a);
    }
    pub fn capture(self: *Queue, a: std.mem.Allocator, blocks: []const p.Block) !void {
        self.clear(a);
        for (blocks[0..@min(blocks.len, call_limit)]) |block| if (block == .tool_call) {
            if (r.panelToolKind(block.tool_call.name) != null) continue;
            const tool = block.tool_call;
            var call = try Call.init(a, tool.name, tool.arguments);
            errdefer call.deinit(a);
            // Oversized calls use the streaming extractor. Match only exact
            // argument bytes if a structured comparison wasn't possible.
            if (call.retry_key == null and call.detail != null and call.kind != .other and call.kind != .background)
                call.retry_key = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, tool.name), tool.arguments);
            try self.items.append(a, call);
        };
    }
    pub fn take(self: *Queue, name: []const u8, a: std.mem.Allocator) !Call {
        if (self.cursor < self.items.items.len) {
            const call = self.items.items[self.cursor];
            self.cursor += 1;
            if (call.kind == Kind.fromName(name)) return call;
            call.deinit(a);
        }
        return Call.init(a, name, "");
    }
};
