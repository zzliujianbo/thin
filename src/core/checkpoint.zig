//! Untrusted displayable checkpoint payload, NOT diagnostic JSONL.
//! Decode checks representability only. validateRequestHistory is a separate,
//! mandatory pre-send check against the actual current request.
//! No credentials, authorization grants, I/O or model execution live here.
const std = @import("std");
const p = @import("protocol.zig");
const cfg = @import("config.zig");
const context = @import("context.zig");
const llm = @import("../llm/llm.zig");
const common = @import("../llm/common.zig");
const chat = @import("../llm/chat.zig");
const responses = @import("../llm/responses.zig");
const codex = @import("../llm/codex.zig");
const anthropic = @import("../llm/anthropic.zig");
const j = @import("../util/json.zig");
const json_bound = @import("../app/json_bound.zig");
const Allocator = std.mem.Allocator;

const todo = @import("todo.zig");
pub const current_version = 9;

pub const TurnStatus = enum { success, failed, canceled, paused };

/// Latest failure only. Never stores original request bytes or credentials.
pub const Recovery = enum { unavailable, saved_context, connection_lost };

pub const TurnStat = struct {
    /// First retained message belonging to this task. Older end-only rows do
    /// not establish ownership of the preceding messages.
    before_messages: ?usize = null,
    /// Number of retained messages preceding the completed turn's display row.
    after_messages: usize,
    status: TurnStatus,
    tool_calls: u32,
    files_edited: ?u32,
    metrics: ?@import("../util/line_stats.zig").Turn = null,
    duration_ms: u64,
};

pub const State = struct {
    version: u32 = current_version,
    /// Tool-prefix provenance only, never configuration or send authority.
    tool_schema_hash: ?[32]u8 = null,
    system: []const u8,
    messages: []const p.Message,
    selector: llm.Selector,
    estimator: context.Estimator,
    last_context_tokens: ?u64,
    /// Session-id lifetime telemetry, not context occupancy. Old archives have
    /// no baseline; never reconstruct paid calls from retained messages.
    usage_totals: ?@import("session_usage.zig").Totals = null,
    /// Archived display/resave metadata; never overrides current declarations.
    context_tokens: ?u32 = null,
    /// UI provenance only; the parent Session owns saving/restoring this flag.
    context_official: bool = false,
    /// Archived output metadata, not permission to change current output policy.
    output_tokens: ?u32 = null,
    output_source: cfg.ReasoningSource = .explicit,
    output_budget_frozen: bool = false,
    permission_id: u64,
    poisoned: bool = false,
    /// Observer continuity only; the Runtime never treats these as authority.
    journal_seq: u64 = 0,
    journal_turn: u64 = 0,
    /// Display-only line counts for resumed tool rows. Never model input, replay
    /// data or send authority; absent in older checkpoints.
    tool_stats: ?[]const ToolStat = null,
    /// Ordered display rows, kept outside messages and all model inputs.
    turn_stats: []const TurnStat = &.{},
    /// Older archives have only the terminal status and message boundaries.
    recovery: ?Recovery = null,
    /// Original protected user input, even after steering or a later retry.
    recovery_goal: ?usize = null,
    /// An unsubmitted draft. Only the session owner may publish or restore it.
    next_suggestion: ?[]const u8 = null,
    /// Null means no plan to publish. Empty means a user clear still needs
    /// to supersede old tool calls and summaries on the next normal turn.
    todos: ?[]const todo.Item = null,

    fn fieldVersion(comptime name: []const u8) u32 {
        if (std.mem.eql(u8, name, "todos")) return 9;
        if (std.mem.eql(u8, name, "recovery") or std.mem.eql(u8, name, "recovery_goal")) return 8;
        if (std.mem.eql(u8, name, "next_suggestion")) return 6;
        if (std.mem.eql(u8, name, "turn_stats")) return 5;
        return 2;
    }

    pub fn jsonStringify(self: State, jw: anytype) !void {
        try jw.beginObject();
        inline for (@typeInfo(State).@"struct".field_names) |field| {
            if (self.version >= comptime fieldVersion(field)) {
                try jw.objectField(field);
                try jw.write(@field(self, field));
            }
        }
        try jw.endObject();
    }

    pub fn sessionUsage(self: State) @import("session_usage.zig").Totals {
        return self.usage_totals orelse .{ .incomplete = true };
    }
};

/// One saved row's file-change counters, keyed by the canonical tool call id.
pub const ToolStat = struct {
    call_id: []const u8,
    modified: u64 = 0,
    added: u64 = 0,
    removed: u64 = 0,
};

pub const max_tool_stats = 256;
pub const max_tool_stat_id = 128;

pub fn encode(a: Allocator, state: State) ![]u8 {
    try validateStructure(a, state);
    var allocating = std.Io.Writer.Allocating.init(a);
    defer allocating.deinit();
    // Keep the outer frame unchanged and write the oldest representable payload.
    var disk = state;
    disk.version = version: {
        if (state.todos != null) break :version 9;
        if (state.recovery != null) break :version 8;
        for (state.messages) |message| for (message.blocks) |block| {
            if (block == .tool_result and block.tool_result.progress != null) break :version 7;
        };
        if (state.next_suggestion != null) break :version 6;
        if (state.turn_stats.len != 0) break :version 5;
        for (state.messages) |message| if (message.origin == .review_instruction) break :version 5;
        for (state.messages) |message| for (message.blocks) |block| {
            if (block == .tool_result and block.tool_result.batch_duration_ms != null) break :version 4;
        };
        break :version 3;
    };
    std.json.Stringify.value(disk, .{ .emit_null_optional_fields = true }, &allocating.writer) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return allocating.toOwnedSlice();
}

// Check UTF-8 and basic bracket balance before strict JSON parsing.
fn preflight(bytes: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    var quoted = false;
    var escaped = false;
    var depth: usize = 0;
    for (bytes) |b| {
        if (quoted) {
            if (escaped) escaped = false else if (b == '\\') escaped = true else if (b == '"') quoted = false;
        } else switch (b) {
            '"' => quoted = true,
            '{', '[' => {
                depth = std.math.add(usize, depth, 1) catch return error.InputLimit;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidJson;
                depth -= 1;
            },
            else => {},
        }
    }
    if (quoted or depth != 0) return error.InvalidJson;
}

fn strictJson(a: Allocator, bytes: []const u8) !std.json.Parsed(j.Value) {
    try preflight(bytes);
    try json_bound.validate(a, bytes);
    return std.json.parseFromSlice(j.Value, a, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    });
}

// std.json accepts numeric strings and integral floats for integer fields, and
// integer enum values. Require the actual DTO JSON types before typed decoding.
fn shape(comptime T: type, v: j.Value) !void {
    return checkShape(T, v, 3);
}

fn checkShape(comptime T: type, v: j.Value, version: u32) !void {
    const legacy = version == 2;
    switch (@typeInfo(T)) {
        .int => {
            if (v != .number_string or v.number_string.len == 0) return error.InvalidType;
            for (v.number_string) |b| if (b < '0' or b > '9') return error.InvalidType;
            _ = std.fmt.parseInt(T, v.number_string, 10) catch return error.InvalidType;
        },
        .bool => if (v != .bool) return error.InvalidType,
        .@"enum" => {
            if (v != .string) return error.InvalidType;
            // std.json also accepts numeric strings as enum tags.
            if ((T == TurnStatus or T == Recovery or T == todo.Status) and std.meta.stringToEnum(T, v.string) == null) return error.InvalidType;
            if (T == p.Message.Origin) {
                const origin = std.meta.stringToEnum(T, v.string) orelse return error.InvalidType;
                if (version < 5 and origin == .review_instruction) return error.InvalidType;
            }
        },
        .optional => |info| if (v != .null) try checkShape(info.child, v, version),
        .pointer => |info| {
            if (info.child == u8) {
                if (v != .string) return error.InvalidType;
                if (!std.unicode.utf8ValidateSlice(v.string)) return error.InvalidUtf8;
            } else {
                if (v != .array) return error.InvalidType;
                if (info.child == todo.Item and v.array.items.len > todo.max_items) return error.TooManyTodos;
                for (v.array.items) |item| try checkShape(info.child, item, version);
            }
        },
        .array => |info| {
            // std.json renders UTF-8 byte arrays as fixed-length strings.
            if (info.child == u8 and v == .string) {
                if (v.string.len != info.len) return error.InvalidType;
                return;
            }
            if (v != .array or v.array.items.len != info.len) return error.InvalidType;
            for (v.array.items) |item| try checkShape(info.child, item, version);
        },
        .@"struct" => |info| {
            if (v != .object) return error.InvalidType;
            inline for (info.field_names) |name| {
                if (T == State and version < comptime State.fieldVersion(name)) {
                    if (v.object.contains(name)) return error.UnknownField;
                } else if (T == TurnStat and comptime (std.mem.eql(u8, name, "before_messages") or std.mem.eql(u8, name, "metrics"))) {
                    // Earlier checkpoints may have only the end boundary and basic counters.
                } else if (legacy and T == p.Message and comptime std.mem.eql(u8, name, "origin")) {
                    if (v.object.contains(name)) return error.UnknownField;
                } else if (T == p.ToolResult and comptime std.mem.eql(u8, name, "progress")) {
                    if (version < 7 and v.object.contains(name)) return error.UnknownField;
                } else if (T == p.ToolResult and comptime std.mem.eql(u8, name, "batch_duration_ms")) {
                    // Optional since v4. Don't broaden the v2/v3 wire schemas.
                    if (version < 4 and v.object.contains(name)) return error.UnknownField;
                } else if (!v.object.contains(name) and !(legacy and T == p.ToolResult and comptime std.mem.eql(u8, name, "denied"))) return error.MissingField;
            }
            var it = v.object.iterator();
            while (it.next()) |kv| {
                inline for (info.field_names, info.field_types) |name, FT| {
                    if (std.mem.eql(u8, name, kv.key_ptr.*)) {
                        try checkShape(FT, kv.value_ptr.*, version);
                        break;
                    }
                } else return error.UnknownField;
            }
        },
        .@"union" => |info| {
            if (v != .object or v.object.count() != 1) return error.InvalidType;
            var it = v.object.iterator();
            const kv = it.next().?;
            inline for (info.field_names, info.field_types) |name, FT| {
                if (std.mem.eql(u8, name, kv.key_ptr.*)) {
                    try checkShape(FT, kv.value_ptr.*, version);
                    return;
                }
            }
            return error.UnknownField;
        },
        else => @compileError("unsupported checkpoint type"),
    }
}

fn discardRetiredField(fields: *std.json.ObjectMap, name: []const u8, comptime T: type) !void {
    const value = fields.get(name) orelse return;
    try shape(T, value);
    _ = fields.swapRemove(name);
}

pub fn decode(a: Allocator, bytes: []const u8) !std.json.Parsed(State) {
    var tree = try strictJson(a, bytes);
    defer tree.deinit();
    if (tree.value != .object) return error.InvalidType;
    const version = tree.value.object.get("version") orelse return error.MissingField;
    try shape(u32, version);
    const disk_version = try std.fmt.parseInt(u32, version.number_string, 10);
    if (disk_version < 2 or disk_version > current_version) return error.UnsupportedVersion;
    const legacy = disk_version == 2;
    // Only v2 may omit later metadata or carry these retired policy fields.
    if (legacy) {
        const fields = &tree.value.object;
        try discardRetiredField(fields, "max_input_tokens", ?u32);
        try discardRetiredField(fields, "input_margin_tokens", u32);
        try discardRetiredField(fields, "input_budget_frozen", bool);
        try discardRetiredField(fields, "input_price_threshold", ?u32);
        try discardRetiredField(fields, "input_price_flat_limit", ?u32);
        try discardRetiredField(fields, "low_price_input", bool);
        // Display-only metadata added later: an older checkpoint simply has no
        // such rows, and must still resume.
        if (!fields.contains("usage_totals")) try fields.put(tree.arena.allocator(), "usage_totals", .null);
        if (!tree.value.object.contains("tool_stats")) try tree.value.object.put(tree.arena.allocator(), "tool_stats", .null);
        // The estimator's calibration window was added later. Older files only
        // carry `per_mille`; resume with an empty window and keep that
        // coefficient until new samples recalibrate it.
        if (tree.value.object.getPtr("estimator")) |estimator| if (estimator.* == .object) {
            const arena = tree.arena.allocator();
            if (!estimator.object.contains("recent")) {
                var recent = j.array(arena);
                for (0..@typeInfo(@FieldType(context.Estimator, "recent")).array.len) |_|
                    try j.append(&recent, .{ .number_string = "0" });
                try j.put(arena, estimator, "recent", recent);
            }
            if (!estimator.object.contains("recent_count")) try j.put(arena, estimator, "recent_count", .{ .number_string = "0" });
            if (!estimator.object.contains("recent_next")) try j.put(arena, estimator, "recent_next", .{ .number_string = "0" });
        };
    }
    try checkShape(State, tree.value, disk_version);
    var parsed = try std.json.parseFromValue(State, a, tree.value, .{});
    errdefer parsed.deinit();
    // A damaged current failure must not fall back to the legacy heuristic.
    if (disk_version == 8 and parsed.value.recovery == null) return error.InvalidHistory;
    if (disk_version >= 9 and parsed.value.todos == null) return error.InvalidHistory;
    parsed.value.version = current_version;
    if (legacy) {
        // v2's leading host context wrapper identifies a saved summary only
        // for persistence. v2 already invalidated stale replay at the actual
        // rewrite; migration must not drop later native blocks or signatures.
        if (parsed.value.messages.len != 0) {
            const first = &@constCast(parsed.value.messages)[0];
            if (first.role == .context and first.replay == null and first.blocks.len == 1 and first.blocks[0] == .text and
                std.mem.startsWith(u8, first.blocks[0].text, context.summary_marker)) first.origin = .summary;
        }
        // No v2 field distinguishes a genuine local call from identical model
        // output. Keep its prose, arguments and results verbatim as ordinary.
    }
    try validateStructure(a, parsed.value);
    return parsed;
}

fn utf8(s: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
}

/// Structural bounds for owned copying or saving, never a request permission.
/// Validate in memory; only encode() needs the escaped JSON representation.
pub fn validateStructure(a: Allocator, state: State) !void {
    if (state.version != current_version) return error.UnsupportedVersion;
    try utf8(state.system);
    if (state.todos) |items| try todo.validate(items);
    if (state.next_suggestion) |draft| try utf8(draft);
    var previous: usize = 0;
    for (state.turn_stats) |stat| {
        if (stat.after_messages < previous or stat.after_messages > state.messages.len) return error.InvalidHistory;
        if (stat.before_messages) |start| if (start < previous or start > stat.after_messages) return error.InvalidHistory;
        previous = stat.after_messages;
    }
    // v9 can also represent a successful turn. Only the older, plan-less
    // formats may infer retry eligibility for a failure lacking provenance.
    if (state.todos != null and state.recovery == null and state.turn_stats.len != 0 and
        previous == state.messages.len and state.turn_stats[state.turn_stats.len - 1].status == .failed)
        return error.InvalidHistory;
    if (state.recovery) |recovery| {
        if (state.turn_stats.len == 0 or state.turn_stats[state.turn_stats.len - 1].status != .failed or
            previous != state.messages.len) return error.InvalidHistory;
        if ((recovery == .unavailable) != (state.recovery_goal == null)) return error.InvalidHistory;
    } else if (state.recovery_goal != null) return error.InvalidHistory;
    if (state.recovery_goal) |goal| {
        if (goal >= state.messages.len or state.messages[goal].role != .user) return error.InvalidHistory;
    }
    if (state.tool_stats) |stats| {
        if (stats.len > max_tool_stats) return error.InputLimit;
        for (stats) |stat| {
            try utf8(stat.call_id);
            if (stat.call_id.len == 0 or stat.call_id.len > max_tool_stat_id) return error.InvalidHistory;
        }
    }
    // Index only explicit command IDs. Ordinary/v2 archives need neither an
    // allocation nor a complete executable call graph to be opened for reading.
    var local_ids = std.StringHashMap(void).init(a);
    defer local_ids.deinit();
    for (state.messages, 0..) |m, i| {
        switch (m.origin) {
            .ordinary => {},
            .review_instruction => if (m.role != .user or m.replay != null or m.blocks.len != 1 or m.blocks[0] != .text) return error.InvalidHistory,
            .summary => if (i != 0 or m.role != .context or m.replay != null or m.blocks.len != 1 or m.blocks[0] != .text) return error.InvalidHistory,
            .local_command => {
                if (m.replay != null) return error.InvalidHistory;
                switch (m.role) {
                    .assistant => {
                        if (m.blocks.len != 2 or m.blocks[0] != .text or m.blocks[1] != .tool_call) return error.InvalidHistory;
                        const call = m.blocks[1].tool_call;
                        if (call.id.len == 0 or !std.mem.eql(u8, call.name, "bash")) return error.InvalidHistory;
                        if ((try local_ids.getOrPut(call.id)).found_existing) return error.InvalidHistory;
                        // A checkpoint can end at assistant commit, before execution.
                        if (i + 1 < state.messages.len and state.messages[i + 1].role == .tool and state.messages[i + 1].origin != .local_command) return error.InvalidHistory;
                    },
                    .tool => {
                        if (m.blocks.len != 1 or m.blocks[0] != .tool_result or i == 0) return error.InvalidHistory;
                        const call = state.messages[i - 1]; // validated on the previous iteration
                        if (call.origin != .local_command or call.role != .assistant or
                            !std.mem.eql(u8, call.blocks[1].tool_call.id, m.blocks[0].tool_result.call_id)) return error.InvalidHistory;
                    },
                    else => return error.InvalidHistory,
                }
            },
        }
        if (m.replay) |r| {
            try utf8(r.scope.connection);
            try utf8(r.scope.model);
            try utf8(r.json);
        }
        for (m.blocks) |b| switch (b) {
            .text, .reasoning => |s| try utf8(s),
            .tool_call => |c| {
                try utf8(c.id);
                try utf8(c.name);
                try utf8(c.arguments);
                if (c.item_id) |id| try utf8(id);
            },
            .tool_result => |r| {
                try utf8(r.call_id);
                try utf8(r.text);
            },
        };
    }
    if (local_ids.count() != 0) for (state.messages) |m| {
        if (m.origin != .ordinary) continue;
        for (m.blocks) |b| switch (b) {
            .tool_call => |call| if (local_ids.contains(call.id)) return error.InvalidHistory,
            .tool_result => |result| if (local_ids.contains(result.call_id)) return error.InvalidHistory,
            else => {},
        };
    };
}

/// Validate the ACTUAL request, independent of persisted selectors, budgets or
/// poison flags. Used before every model boundary, including fake models.
pub fn validateRequestHistory(a: Allocator, req: p.Request) !void {
    const wire = try validateRequestHistoryWire(a, req);
    a.free(wire);
}

/// Validate and return the exact outgoing wire payload for callers that can
/// reuse it without re-encoding. The caller owns the returned slice.
pub fn validateRequestHistoryWire(a: Allocator, req: p.Request) ![]u8 {
    const proto = req.scope.protocol;
    if (proto == .auto) return error.InvalidSelector;
    const codec = req.codec orelse p.defaultCodec(proto) orelse return error.InvalidSelector;
    const wire_proto: p.Protocol = switch (codec) {
        .chat => .chat,
        .responses, .codex_responses => .responses,
        .anthropic => .anthropic,
    };
    if (wire_proto != proto) return error.IncompatibleModelProtocol;
    try validateStructure(a, .{ .system = req.system, .messages = req.messages, .selector = llm.Selector.init(wire_proto), .estimator = .{}, .last_context_tokens = null, .permission_id = 0 });
    try common.validateRequestScopeAndToolNames(req, wire_proto);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var ids = std.StringHashMap(void).init(t);
    for (req.messages) |m| {
        if (m.role == .tool and m.blocks.len == 0) return error.InvalidHistory;
        for (m.blocks) |b| switch (b) {
            .text => if (m.role == .tool) return error.InvalidHistory,
            .reasoning => if (m.role != .assistant) return error.InvalidHistory,
            .tool_call => |call| {
                if (m.role != .assistant or call.name.len == 0) return error.InvalidHistory;
                if (proto != .responses and call.item_id != null) return error.InvalidHistory;
                try common.checkUnique(&ids, call.id);
                const args = try strictJson(t, call.arguments);
                if (args.value != .object) return error.InvalidToolArguments;
            },
            .tool_result => if (m.role != .tool) return error.InvalidHistory,
        };
        if (m.replay) |r| {
            const native = try strictJson(t, r.json);
            switch (wire_proto) {
                .chat => try validateChat(t, m, native.value),
                .responses => try validateResponses(m, native.value),
                .anthropic => {
                    const blocks = try anthropic.nativeBlocks(t, native.value);
                    if (!r.retain_turn or blocks.len != m.blocks.len) return error.NativeMismatch;
                    for (blocks, m.blocks) |x, y| if (!sameBlock(x, y)) return error.NativeMismatch;
                },
                .auto => unreachable,
            }
        }
    }
    // boundaries allocates before some errors; the temporary arena owns failures.
    _ = try context.boundaries(t, req.messages);
    // Exercise actual outgoing history validation and native-reasoning requirements.
    // No network calls.
    return switch (codec) {
        .chat => try chat.encode(a, req),
        .responses => try responses.encode(a, req),
        .codex_responses => try codex.encode(a, req),
        .anthropic => try anthropic.encode(a, req),
    };
}

fn sameCall(a: p.ToolCall, b: p.ToolCall) bool {
    return common.eq(a.id, b.id) and common.eq(a.name, b.name) and common.eq(a.arguments, b.arguments) and
        (if (a.item_id) |id| b.item_id != null and common.eq(id, b.item_id.?) else b.item_id == null);
}

fn sameBlock(a: p.Block, b: p.Block) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .text => |s| common.eq(s, b.text),
        .reasoning => |s| common.eq(s, b.reasoning),
        .tool_call => |c| sameCall(c, b.tool_call),
        .tool_result => false,
    };
}

fn validateResponses(m: p.Message, native: j.Value) !void {
    const Match = struct {
        remaining: []const p.Block,
        mismatch: bool = false,

        pub fn append(self: *@This(), block: p.Block) error{}!void {
            // Finish validating native parts even after a canonical mismatch.
            if (self.remaining.len == 0 or !sameBlock(block, self.remaining[0])) {
                self.mismatch = true;
            } else self.remaining = self.remaining[1..];
        }
    };
    var match = Match{ .remaining = m.blocks };
    const out = try responses.projectOutput(native, &match);
    if (match.mismatch or match.remaining.len != 0 or (out.retain_turn and !m.replay.?.retain_turn)) return error.NativeMismatch;
}

fn optionalText(v: j.Value, key: []const u8) ![]const u8 {
    const field = j.get(v, key) orelse return "";
    if (field == .null) return "";
    return j.string(field) orelse error.InvalidReplay;
}

fn validateChat(a: Allocator, m: p.Message, native: j.Value) !void {
    if (!common.eq(try common.text(native, "role"), "assistant")) return error.InvalidReplay;
    try common.chatCalls(native);
    const content = try optionalText(native, "content");
    const refusal = try optionalText(native, "refusal");
    const text = try chat.replayText(content, refusal);
    const reasoning = try optionalText(native, "reasoning_content");
    var text_offset: usize = 0;
    var reason_offset: usize = 0;
    const calls = if (j.get(native, "tool_calls")) |v| if (v == .null) &.{} else try common.list(v) else &.{};
    var count: usize = 0;
    var retain = !common.onlyKeys(native, &.{ "role", "content", "tool_calls" });
    for (m.blocks) |b| switch (b) {
        .text => |s| {
            if (!std.mem.startsWith(u8, text[text_offset..], s)) return error.NativeMismatch;
            text_offset += s.len;
        },
        .reasoning => |s| {
            if (!std.mem.startsWith(u8, reasoning[reason_offset..], s)) return error.NativeMismatch;
            reason_offset += s.len;
        },
        .tool_call => |call| {
            if (count >= calls.len) return error.NativeMismatch;
            // Canonical blocks keep first-arrival order; native calls keep wire
            // index order. Both sides have unique IDs, so ID matching plus the
            // final count check establishes exact one-to-one coverage.
            const v = matched: {
                for (calls) |candidate| {
                    if (common.eq(try common.text(candidate, "id"), call.id)) break :matched candidate;
                }
                return error.NativeMismatch;
            };
            const f = j.get(v, "function").?;
            if (!sameCall(call, .{ .id = try common.text(v, "id"), .name = try common.text(f, "name"), .arguments = try common.text(f, "arguments") })) return error.NativeMismatch;
            retain = retain or !common.onlyKeys(v, &.{ "id", "type", "function" }) or !common.onlyKeys(f, &.{ "name", "arguments" });
            count += 1;
        },
        .tool_result => return error.NativeMismatch,
    };
    _ = a;
    if (text_offset != text.len or reason_offset != reasoning.len or count != calls.len or
        (retain and !m.replay.?.retain_turn)) return error.NativeMismatch;
}

// Tests construct actual requests explicitly; no production combination wrapper.
